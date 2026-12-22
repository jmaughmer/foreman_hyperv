# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the address the cluster gives its own nodes, and the hardened
# transport rules. The override stays the operator's
# word; discovery is the machine's — Get-ClusterNetworkInterface answers
# node→address for EVERY node from any node of the cluster (the documented
# shape: three nodes, two cluster networks), and the
# pick rule is the documented one: an interface counts for placement traffic
# only when its cluster network carries Role = 3 (cluster AND client — the
# management net; the internal-only net answers Role = 1 and holds
# the 198.51.100.x addresses no client can dial). Anything the rule cannot pick
# is REFUSED with the node named, never guessed: no interface, no
# client-role interface, an address that is not IPv4, or more than one
# candidate. The composition rule is the other half of the matrix: the
# http+negotiate transport composes for any identity; the
# https+negotiate transport composes ONLY for a name a certificate can be
# verified against — an IPv4 identity under https stays refused, because
# there is no hostname-verified path to an IP endpoint and the
# fix for that (ssl_verify false) is exactly what this plugin refuses to
# force on an operator. The trust the https rows needed came from an
# explicit CA file — fog's hyperv_ca_trust_path — so the compute resource
# carries one.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervNodeDiscoveryTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_HOST = 'node1.example.com'
  CR_URL = "http://#{CR_HOST}:5985/wsman".freeze
  CR_URL_TLS = "https://#{CR_HOST}:5986/wsman".freeze
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  OWNER_NODE = 'NODE2'
  DISCOVERED_IP = '192.0.2.67'
  CA_FILE = '/etc/pki/test-ca/ca.crt'

  # The cluster's MSI-row answer in the documented shape: three
  # nodes on the client-role (3) management net, the same three on the
  # internal-only (1) net, and the answering cluster named.
  DOCUMENTED_ANSWER = {
    'clusterName' => 'mock-cluster',
    'interfaces' => [
      { 'node' => 'node1', 'adapter' => 'node1 - vEthernet (External)',
        'network' => 'Cluster Network 1', 'address' => '192.0.2.66', 'netRole' => 3 },
      { 'node' => 'node2', 'adapter' => 'node2 - vEthernet (External)',
        'network' => 'Cluster Network 1', 'address' => '192.0.2.67', 'netRole' => 3 },
      { 'node' => 'node3', 'adapter' => 'node3 - vEthernet (External)',
        'network' => 'Cluster Network 1', 'address' => '192.0.2.68', 'netRole' => 3 },
      { 'node' => 'node1', 'adapter' => 'node1 - Ethernet 2',
        'network' => 'Cluster Network 2', 'address' => '198.51.100.66', 'netRole' => 1 },
      { 'node' => 'node2', 'adapter' => 'node2 - Ethernet 2',
        'network' => 'Cluster Network 2', 'address' => '198.51.100.67', 'netRole' => 1 },
      { 'node' => 'node3', 'adapter' => 'node3 - Ethernet 2',
        'network' => 'Cluster Network 2', 'address' => '198.51.100.68', 'netRole' => 1 }
    ]
  }.freeze

  StdoutDouble = Struct.new(:stdout)
  RoleDouble = Struct.new(:owner_node)

  class RolesDouble
    def initialize(roles)
      @roles = roles
    end

    def all(**)
      @roles
    end
  end

  # The CR's own fog client. run_cmd answers with a canned stdout so the
  # suite drives the discovery parser through whatever shapes it likes;
  # everything unscripted is recorded, so "the address read never ran" is a
  # claim over the fog surface, not a guess.
  class CrFog
    # Fog's collection contract the cache scope rides: #all answers the wire,
    # #load rebuilds rows from cached attribute hashes.
    ClusterRow = Struct.new(:name, :attributes)

    class ClustersListing
      def all
        [ClusterRow.new('mock-cluster', { name: 'mock-cluster' })]
      end

      def load(list)
        list.map { |attrs| ClusterRow.new(attrs[:name], attrs) }
      end
    end

    attr_reader :fog_calls, :servers_get_calls, :run_cmd_calls

    def initialize(roles: nil, address_answer: nil, address_answers: nil)
      @roles = roles
      @address_answer = address_answer
      @address_answers = address_answers
      @fog_calls = []
      @servers_get_calls = []
      @run_cmd_calls = []
    end

    def supports_clusters?
      true
    end

    def clusters
      @clusters ||= ClustersListing.new
    end

    # fog-core's Compute#_clusters: the raw collection answer behind clusters.
    def _clusters(_filters = nil)
      clusters.all
    end

    def cluster_virtual_machine_roles
      @fog_calls << [:cluster_virtual_machine_roles, []]
      @roles
    end

    def run_cmd(script, _skip_json: nil)
      @run_cmd_calls << script
      answer = @address_answers ? @address_answers.shift : @address_answer
      StdoutDouble.new(answer)
    end

    def servers
      self
    end

    def get(id, **kwargs)
      @servers_get_calls << [id, kwargs]
      nil
    end

    def method_missing(name, *args)
      @fog_calls << [name, args]
      nil
    end

    def respond_to_missing?(name, include_all = false)
      %i[servers get cluster_virtual_machine_roles supports_clusters? run_cmd clusters
         _clusters].include?(name) || super
    end
  end

  class NodeFog
    attr_reader :get_calls

    def initialize(vm = :node_vm)
      @vm = vm
      @get_calls = []
    end

    def servers
      self
    end

    def get(id, **kwargs)
      @get_calls << [id, kwargs]
      @vm
    end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level discovery semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def build_cr(overrides: nil, url: CR_URL, fog: CrFog.new, ca_trust_path: nil)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.stubs(:id).returns(7) # a persisted resource: the route cache is keyed by it
    cr.hyperv_node_overrides = overrides
    cr.hyperv_ca_trust_path = ca_trust_path
    cr.stubs(:client).returns(fog)
    [cr, fog]
  end

  def documented_answer
    Marshal.load(Marshal.dump(DOCUMENTED_ANSWER))
  end

  # ---- the script: one shell, a witness, both cluster legs, no pipeline-breaking shortcuts ----

  def test_the_address_script_witnesses_the_answering_cluster_first
    script = ForemanHyperv::Hyperv.new.send(:cluster_node_address_script)
    assert_includes script, '$cluster = Get-Cluster'
    assert_includes script, 'clusterName = [string]$cluster.Name'
  end

  def test_the_address_script_reads_both_cluster_legs_and_breaks_no_pipeline_rules
    script = ForemanHyperv::Hyperv.new.send(:cluster_node_address_script)
    assert_includes script, '@(Get-ClusterNetwork)'
    assert_includes script, '@(Get-ClusterNetworkInterface'
    assert_includes script, "$WarningPreference = 'SilentlyContinue'"
    assert_includes script, 'ConvertTo-Json -Compress -Depth 4'
    assert_not script.include?('Select-Object -First'), 'early termination kills cluster pipelines'
    assert_includes script, 'node = [string]$_.Node'
    assert_not script.include?('$_.Node.Name'),
               'Node answers a STRING on the live cluster — .Node.Name read empty and dropped every row (live row)'
  end

  # The preference change must stay inside this shell: a top-level assignment
  # mutates the runspace global, and a shared listener session would carry
  # SilentlyContinue into whatever shell runs next on it.
  def test_the_address_script_scopes_its_warning_preference_inside_a_scriptblock
    script = ForemanHyperv::Hyperv.new.send(:cluster_node_address_script)
    assert script.strip.start_with?('& {'), 'the body must be invoked as a scriptblock'
    assert script.strip.end_with?('}'), 'the scriptblock must close the body'
    assert_match(/\A& \{\n {2}\$WarningPreference/, script,
                 'the preference assignment sits inside the scriptblock, not at the runspace top level')
    assert_not script.strip.match?(/\A\$WarningPreference/),
               'the runspace-global $WarningPreference is never mutated'
  end

  # ---- the pick rule, over the documented answer ----

  def test_the_documented_answer_yields_each_nodes_ipv4_on_the_client_role_network
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(documented_answer)))
    { 'node1' => '192.0.2.66', 'node2' => '192.0.2.67', 'node3' => '192.0.2.68' }.each do |node, ip|
      assert_equal ip, cr.send(:discover_node_address, node)
    end
  end

  def test_names_match_case_insensitively_and_a_fqdn_is_read_by_its_first_label
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(documented_answer)))
    assert_equal DISCOVERED_IP, cr.send(:discover_node_address, OWNER_NODE)
    assert_equal DISCOVERED_IP, cr.send(:discover_node_address, 'node2.lab.example.com')
  end

  def test_a_node_only_on_internal_networks_is_refused_by_name_and_reason
    answer = documented_answer
    answer['interfaces'] = answer['interfaces'].reject { |i| i['node'] == 'node3' && i['netRole'] == 3 }
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'NODE3') }
    assert_includes error.message, 'node3', 'the refusal must name the node it could not address'
    assert_includes error.message.downcase, 'client', 'the refusal must say the interfaces were not client-role'
  end

  def test_an_unknown_node_is_refused_by_name
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(documented_answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'node9') }
    assert_includes error.message, 'node9'
  end

  def test_two_client_role_addresses_refuse_the_pick_and_name_both
    answer = documented_answer
    answer['interfaces'] << { 'node' => 'node2', 'adapter' => 'node2 - Backup',
                              'network' => 'Cluster Network 3', 'address' => '203.0.113.7', 'netRole' => 3 }
    answer['interfaces'] << { 'node' => 'node2', 'adapter' => 'stale',
                              'network' => 'Cluster Network 9', 'address' => '203.0.113.9', 'netRole' => 3 }
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'node2') }
    assert_includes error.message, '203.0.113.7'
    assert_includes error.message, '203.0.113.9', 'the refusal names the candidates it refused to choose between'
  end

  def test_a_non_ipv4_client_role_address_is_refused_not_dialed
    answer = documented_answer
    answer['interfaces'] = answer['interfaces'].map do |i|
      i['node'] == 'node2' && i['netRole'] == 3 ? i.merge('address' => 'fe80::a1b2') : i
    end
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'node2') }
    assert_includes error.message, 'fe80::a1b2', 'the refusal names the address it could not dial'
  end

  def test_an_address_that_only_looks_like_a_dotted_quad_is_refused
    answer = documented_answer
    answer['interfaces'] = answer['interfaces'].map do |i|
      i['node'].casecmp?('NODE2') && i['netRole'] == 3 ? i.merge('address' => '999.999.999.999') : i
    end
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'NODE2') }
    assert_includes error.message, '999.999.999.999',
                    'the octets are parsed, not counted: four numbers with dots is not four octets'
  end

  def test_the_address_read_runs_once_per_compute_resource_instance
    fog = CrFog.new(address_answer: Fog::JSON.encode(documented_answer))
    cr, = build_cr(fog: fog)
    cr.send(:discover_node_address, 'node2')
    cr.send(:discover_node_address, 'node3')
    assert_equal 1, fog.run_cmd_calls.size, 'the whole cluster answers one read; two lookups are not two reads'
  end

  # ---- envelope refusals: the same refuse-dont-guess discipline as the capacity read ----

  def test_silence_and_undecodable_answers_are_refused
    ['', '   ', 'Cluster Network 1', '{"clusterName": "mock-cluster" oops'].each do |answer|
      cr, = build_cr(fog: CrFog.new(address_answer: answer))
      assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, OWNER_NODE) }
    end
  end

  # A bad reply must not poison the key: the cache stores only a validated
  # answer, so the transient empty reply raises, stores nothing, and the
  # next request's resource reads live and succeeds. The old shape cached
  # the raw stdout BEFORE validation, so one transient bad reply poisoned
  # every later request for the full TTL. (Within one instance the read is
  # memoised, refusal included — the cross-request claim is the cache's.)
  def test_a_bad_address_reply_stores_nothing_and_the_next_request_reads_live
    fog = CrFog.new(address_answers: ['', Fog::JSON.encode(documented_answer)])
    cr = persisted_cr(fog)
    key = node_addresses_key(cr)
    Rails.cache.delete(key)

    assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'node2') }
    assert_nil Rails.cache.read(key), 'the failed read stored nothing — the key stays empty'

    cr2 = persisted_cr(fog)
    assert_equal DISCOVERED_IP, cr2.send(:discover_node_address, 'node2'),
                 'the next request reads live and succeeds'
    assert_equal 2, fog.run_cmd_calls.size, 'the retry read live — the bad answer was never trusted'
  ensure
    Rails.cache.delete(key) if defined?(key) && key
  end

  # The persisted shape core's cache requires (cache_enabled? asks both), the
  # flap suite's build_persisted_cr pattern.
  def persisted_cr(fog)
    cr, = build_cr(fog: fog)
    cr.stubs(:persisted?).returns(true)
    cr.stubs(:caching_enabled?).returns(true)
    cr
  end

  def node_addresses_key(cr)
    "#{cr.send(:cache).send(:cache_key)}#{cr.send(:node_addresses_cache_key)}"
  end

  def test_an_answer_without_the_answering_cluster_is_refused
    answer = documented_answer
    answer['clusterName'] = ''
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, OWNER_NODE) }
    assert_includes error.message.downcase, 'cluster'
  end

  def test_a_cluster_answering_no_interfaces_at_all_is_a_refused_contradiction
    [
      { 'clusterName' => 'mock-cluster', 'interfaces' => [] },
      { 'clusterName' => 'mock-cluster', 'interfaces' => nil },
      { 'clusterName' => 'mock-cluster' }
    ].each do |answer|
      cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
      assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, OWNER_NODE) }
    end
  end

  # ConvertTo-Json collapses a one-element array to a bare object (the
  # same lesson the capacity read carries); the
  # single-homed cluster must still read as a list.
  def test_a_single_interface_answer_stays_a_list
    answer = documented_answer.merge('interfaces' => documented_answer['interfaces'].first)
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(answer)))
    assert_equal '192.0.2.66', cr.send(:discover_node_address, 'NODE1')
  end

  # ---- the composition: override wins, discovery fills, R17 now names what it refuses ----

  def test_the_discovered_address_composes_the_http_endpoint
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(documented_answer)))
    assert_equal "http://#{DISCOVERED_IP}:5985/wsman", cr.send(:node_endpoint, OWNER_NODE)
  end

  def test_kerberos_dials_a_node_by_its_full_name
    [{ hyperv_transport: 'kerberos' }, { hyperv_realm: 'EXAMPLE.COM' }].each do |settings|
      cr, fog = build_cr
      cr.assign_attributes(settings)

      assert_equal 'http://node2.example.com:5985/wsman', cr.send(:node_endpoint, OWNER_NODE)
      assert_equal 'http://node2.lab.example.com:5985/wsman', cr.send(:node_endpoint, 'node2.lab.example.com')
      assert_empty fog.run_cmd_calls, 'the name needs no address read'
    end
  end

  def test_kerberos_takes_the_domain_from_the_endpoint_report_or_refuses
    cr, fog = build_cr(url: 'http://node1:5985/wsman')
    cr.hyperv_transport = 'kerberos'

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:node_endpoint, OWNER_NODE) }
    assert_includes error.message, 'hyperv_node_overrides'

    fog.define_singleton_method(:local_host_names) { ['node1', 'node1.example.com'] }
    assert_equal 'http://node2.example.com:5985/wsman', cr.send(:node_endpoint, OWNER_NODE)
  end

  def test_kerberos_refuses_an_ip_override_before_any_node_read
    [{ hyperv_transport: 'kerberos' }, { hyperv_realm: 'EXAMPLE.COM' }].each do |settings|
      fog = CrFog.new(address_answer: nil)
      cr, = build_cr(overrides: "node2 = #{DISCOVERED_IP}", fog: fog)
      cr.assign_attributes(settings)

      error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:node_endpoint, OWNER_NODE) }
      assert_includes error.message, DISCOVERED_IP
      assert_includes error.message.downcase, 'kerberos'
      assert_empty fog.run_cmd_calls, 'the invalid identity is refused before a node operation'
    end
  end

  def test_kerberos_accepts_a_full_name_override
    cr, = build_cr(overrides: 'node2 = node2.lab.example.com')
    cr.hyperv_transport = 'kerberos'

    assert_equal 'http://node2.lab.example.com:5985/wsman', cr.send(:node_endpoint, OWNER_NODE)
  end

  def test_an_override_may_name_a_host_with_an_underscore
    cr, = build_cr(overrides: 'hv_02 = hv_02.example.com:5985')
    cr.valid?

    assert_empty cr.errors[:hyperv_node_overrides]
    assert_equal 'http://hv_02.example.com:5985/wsman', cr.send(:node_endpoint, 'HV_02')
  end

  def test_an_override_never_makes_the_address_read_run
    fog = CrFog.new(address_answer: nil)
    cr, = build_cr(overrides: "node2 = #{DISCOVERED_IP}", fog: fog)
    assert_equal "http://#{DISCOVERED_IP}:5985/wsman", cr.send(:node_endpoint, OWNER_NODE)
    assert_empty fog.run_cmd_calls, 'the operator word wins without asking the cluster'
  end

  def test_the_https_resource_now_composes_a_named_override_endpoint
    cr, = build_cr(overrides: 'node2 = node2.lab.example.com', url: CR_URL_TLS,
                   fog: CrFog.new(address_answer: nil), ca_trust_path: CA_FILE)
    assert_equal 'https://node2.lab.example.com:5986/wsman', cr.send(:node_endpoint, OWNER_NODE)
  end

  def test_an_https_resource_refuses_an_ip_override_and_names_the_verification_reason
    cr, = build_cr(overrides: "node2 = #{DISCOVERED_IP}", url: CR_URL_TLS,
                   fog: CrFog.new(address_answer: nil))
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:node_endpoint, OWNER_NODE) }
    assert_includes error.message, "https://#{DISCOVERED_IP}:5986/wsman",
                    'the refusal names the composed endpoint it refused to dial'
    assert_includes error.message.downcase, 'hostname', 'the reason is certificate hostname verification'
  end

  def test_an_https_resource_refuses_a_discovered_ip_address_for_the_same_reason
    cr, = build_cr(fog: CrFog.new(address_answer: Fog::JSON.encode(documented_answer)), url: CR_URL_TLS)
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:node_endpoint, OWNER_NODE) }
    assert_includes error.message.downcase, 'hostname'
  end

  # ---- the strict IPv4 shape, and the empty-hosts refusal ----

  def test_plain_ipv4_accepts_only_the_strict_dotted_quad
    cr, = build_cr(fog: CrFog.new(address_answer: nil))

    assert cr.send(:plain_ipv4?, '192.0.2.66')
    assert cr.send(:plain_ipv4?, '203.0.113.7')
    assert_not cr.send(:plain_ipv4?, '192.0.2.1/24'), 'a CIDR string is not an address the wire can dial'
    assert_not cr.send(:plain_ipv4?, '999.999.999.999'), 'the octets are parsed, not counted'
    assert_not cr.send(:plain_ipv4?, 'fe80::a1b2')
    assert_not cr.send(:plain_ipv4?, '192.0.2')
    assert_not cr.send(:plain_ipv4?, '')
    assert_not cr.send(:plain_ipv4?, nil)
  end

  def test_a_node_answering_no_hosts_is_refused_not_crashed_on_nil
    cr, = build_cr(fog: CrFog.new(address_answer: nil))
    empty_client = Object.new
    def empty_client.hosts
      []
    end

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:routed_config_root, empty_client, 'NODE2') }
    assert_includes error.message, 'NODE2', 'the refusal names the node it could not root'
  end

  # The read's failure rides the gate as a carrier, never as a formatted
  # message: Foreman::Exception#message prefixes its error code and class, and
  # that prefix must not land mid-sentence inside the outer refusal. The gate
  # builds exactly one OperationRefused: the node named once, the reason once,
  # and no second error-code prefix.
  def test_a_read_failure_rides_the_gate_as_one_refusal_with_one_prefix
    fog = CrFog.new(address_answer: nil)
    fog.stubs(:run_cmd).raises(RuntimeError, 'the winrm leg failed')
    cr, = build_cr(fog: fog)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:discover_node_address, 'node2') }
    assert_includes error.message, 'the cluster address read did not answer (RuntimeError).',
                    'the reason rides the outer refusal, translated and sanitized'
    assert_includes error.message, 'node2'
    assert_equal 1, error.message.scan('[ForemanHyperv::OperationRefused]').size,
                 'no second error-code prefix lands mid-sentence'
  end

  # ---- the per-node instance: the trust the https row needed rides the fog option ----

  def test_the_per_node_client_carries_the_ca_trust_path_only_when_the_resource_names_one
    fog = CrFog.new(address_answer: Fog::JSON.encode(documented_answer))
    with_trust, = build_cr(fog: fog, ca_trust_path: CA_FILE)
    Fog::Compute.expects(:new).with do |options|
      options[:hyperv_ca_trust_path] == CA_FILE && options[:hyperv_endpoint] == "http://#{DISCOVERED_IP}:5985/wsman"
    end.returns(Object.new)
    with_trust.send(:client_for_node, OWNER_NODE)

    Fog::Compute.expects(:new).with { |options| !options.key?(:hyperv_ca_trust_path) }.returns(Object.new)
    without_trust, = build_cr(fog: fog)
    without_trust.send(:client_for_node, OWNER_NODE)
  end

  # The trust is not a per-node-only decoration: the resource's OWN client runs
  # the address read, the cluster reads and test_connection, and over https
  # every one of them hits the same certificate (row 3 of the revalidation row:
  # a trust-less main client turned the designed https+IP composition refusal
  # into an SSLError before the composition was ever reached).
  def test_the_resources_own_client_carries_the_ca_trust_path_only_when_named
    with_trust, = build_cr(ca_trust_path: CA_FILE)
    with_trust.unstub(:client)
    Fog::Compute.expects(:new).with do |options|
      options[:hyperv_ca_trust_path] == CA_FILE && options[:hyperv_endpoint] == CR_URL
    end.returns(Object.new)
    with_trust.send(:client)

    without_trust, = build_cr
    without_trust.unstub(:client)
    Fog::Compute.expects(:new).with { |options| !options.key?(:hyperv_ca_trust_path) }.returns(Object.new)
    without_trust.send(:client)
  end

  # ---- the read ladder: override, self, discovery, refusal ----

  def test_a_role_from_a_discovered_node_is_read_on_the_per_node_client_at_the_discovered_ip
    fog = CrFog.new(roles: RolesDouble.new([RoleDouble.new(OWNER_NODE)]),
                    address_answer: Fog::JSON.encode(documented_answer))
    cr, = build_cr(fog: fog)
    node_fog = NodeFog.new
    cr.stubs(:client_for_node).with(OWNER_NODE.downcase).returns(node_fog)

    vm = cr.send(:vm_from_cluster_owner, VM_GUID)

    assert_equal :node_vm, vm
    assert_equal [[VM_GUID, { computer_name: DISCOVERED_IP }]], node_fog.get_calls,
                 'the read goes to the per-node client addressed by the DISCOVERED address — the ' \
                 'unqualified name still never reaches fog\'s completion sink (R22)'
    assert_empty fog.servers_get_calls
    assert_equal OWNER_NODE.downcase, cr.cluster_route_identity(VM_GUID),
                 'the routed read warms the route with the NODE NAME (canonical lower, as P-C1 ' \
                 'stores it): the next power request ' \
                 're-resolves the address (a stored IP outlives its own move), reaching the node ' \
                 'without the endpoint-read dead end (the endpoint answers NotFound for clustered machines)'
  end

  def test_a_discovery_refusal_travels_up_naming_the_node_rather_than_faking_no_owner
    fog = CrFog.new(roles: RolesDouble.new([RoleDouble.new('NODE9')]), address_answer: '')
    cr, = build_cr(fog: fog)
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.send(:vm_from_cluster_owner, VM_GUID) }
    assert_includes error.message, 'node9'
    assert_empty fog.servers_get_calls
  end

  def test_the_endpoint_serving_its_own_node_never_runs_the_address_read
    fog = CrFog.new(roles: RolesDouble.new([RoleDouble.new('NODE1')]),
                    address_answer: Fog::JSON.encode(documented_answer))
    cr, = build_cr(fog: fog)
    vm = cr.send(:vm_from_cluster_owner, VM_GUID)
    assert_nil vm
    assert_equal [[VM_GUID, { computer_name: CR_HOST }]], fog.servers_get_calls,
                 'the self rung keeps reading on the CR client, addressed by the endpoint host'
    assert_empty fog.run_cmd_calls, 'a node the endpoint serves itself has nothing to discover'
  end

  # ---- the trust attribute: refused at save, not sanitized (the the contract discipline) ----

  def test_the_trust_path_is_refused_at_save_unless_it_is_a_bare_absolute_path
    [CA_FILE].each do |value|
      cr, = build_cr(ca_trust_path: value)
      assert cr.valid?, "#{value.inspect} must validate: #{cr.errors.full_messages}"
    end
    ['relative/ca.crt', '/etc/pki/la`b/ca.crt', '/etc/pki/$(x)/ca.crt', '/etc/pki/la b/ca.crt',
     'ca.crt', '/etc/pki/../etc/ca.crt'].each do |value|
      cr, = build_cr(ca_trust_path: value)
      assert_not cr.valid?, "#{value.inspect} must be refused"
    end
  end

  def test_a_blank_trust_path_is_valid_and_reaches_no_error
    [nil, '', '   '].each do |value|
      cr, = build_cr(ca_trust_path: value)
      assert cr.valid?, "blank trust must validate (#{value.inspect}): #{cr.errors.full_messages}"
    end
  end
end
