# frozen_string_literal: true

# hygiene: size-exempt

module ForemanHyperv
  # What the endpoint actually is, read from the host rather than settings.
  # Whether it sits on a cluster, which name the host gives itself, and whether
  # a page's machine lives on the machine the endpoint dials — all reads, each
  # with its own measured answers and wire faults. No indeterminate answer may
  # ever read as stand-alone — stand-alone licenses deleting a disk. Included
  # into ForemanHyperv::Hyperv; all private.
  module EndpointIdentity
    # arm (a): the cluster membership read is one minimal-property WQL
    # query against the cluster's own namespace — the same fog run_wql path
    # supports_clusters? uses (which appends the `/*` grammar itself), pinned
    # by red test to this exact query string and namespace.
    CLUSTER_MEMBERSHIP_QUERY = 'SELECT Name FROM MSCluster_Cluster'
    CLUSTER_MEMBERSHIP_NAMESPACE = 'root/mscluster'

    # The three wire answers that read, through this exact query path, as "not
    # clustered" (all measured through the fog wire): WSMAN 1359 — the cluster
    # WMI provider has nothing to answer with on a non-joined machine; WMI
    # 2150858778 — the MSCluster_* classes are absent; and WMI 2150858752
    # quoted with the namespace-rejection sentence — WSMan refuses the query
    # namespace itself, the answer of a machine whose failover-clustering
    # feature was never installed at all. That code is the generic
    # WBEM_ERR_FAILED, so the sentence is required with it — the code alone
    # says nothing. Anything else, auth and transport failures included, is
    # indeterminate.
    WIRE_CODE_CLUSTER_UNAVAILABLE = 1359
    WIRE_CODE_FEATURE_ABSENT = 2_150_858_778
    WIRE_CODE_NAMESPACE_REFUSED = 2_150_858_752

    # The dual configured-marker, each read by a named primitive — NAMED =
    # OPEN/READ, never a metadata or existence check: the registry key is opened
    # and its values enumerated (Get-ItemProperty, measured to answer a missing
    # key with ItemNotFoundException) and the file is opened and its first line
    # read (Get-Content — Get-Item never opens a file an ACL denies us).
    MARKER_READS = {
      params_registry: {
        cmdlet: 'Get-ItemProperty',
        path: 'HKLM:\SYSTEM\CurrentControlSet\Services\ClusSvc\Parameters'
      }.freeze,
      clusdb_file: {
        cmdlet: 'Get-Content',
        args: '-TotalCount 1',
        path: 'C:\Windows\Cluster\CLUSDB'
      }.freeze
    }.freeze

    # The belt-and-braces cluster-service state read, WDAC/CLM-safe: built-in
    # cmdlets only (Get-Service plus the two store reads below) — no Add-Type,
    # no P/Invoke, so constrained-language and app-control hosts answer like
    # everyone else. A present-and-Running (or StartPending) ClusSvc is
    # membership; Stopped with its service record present is the
    # feature-installed-never-running shape the dual markers already cleared;
    # an absent service is stand-alone only when its record AND directory are
    # gone too. Every denied, unreadable, or unknown shape is indeterminate.
    CLUSTER_SERVICE_RUNNING_STATES = %w[Running StartPending].freeze

    # The two stores the service-state read additionally asks about, same
    # named-primitive discipline: the service record is the ClusSvc service key,
    # and the cluster directory is NOT a configured marker — an evicted node
    # keeps it as an empty husk — so the gate consults it only beside a missing
    # service record, where the rule names it.
    SERVICE_RECORD_READ = {
      cmdlet: 'Get-ItemProperty',
      path: 'HKLM:\SYSTEM\CurrentControlSet\Services\ClusSvc'
    }.freeze
    CLUSTER_DIRECTORY_READ = {
      cmdlet: 'Get-Item',
      path: 'C:\Windows\Cluster'
    }.freeze

    # The self rung's refusal: a target that is not the endpoint's own
    # machine is per-node territory, and per-node addressing needs an
    # identity. Failing closed here is the pre-registered shipping state,
    # not a bug.
    SELF_RUNG_REFUSAL =
      N_('Creating a virtual machine on a computer other than this compute ' \
         'resource’s own endpoint needs per-node addressing: the name the endpoint ' \
         'gives itself did not match, and no node→endpoint override and no cluster ' \
         'address read routed the target. Nothing was asked of the host and nothing ' \
         'was created.')

    # The stored membership verdict, one cache TTL. The key is deliberately
    # NOT scope-prefixed like the listing keys: the scope is derived from the
    # cluster the verdict names, so a scoped verdict key would ask the
    # verdict it is storing.
    CLUSTER_VERDICT_CACHE_KEY = :hyperv_cluster_verdict

    private

    # -- the stand-alone create gate -----------------------------------

    # arm (a): one minimal-property WQL read of the cluster itself, through
    # fog's run_wql (it appends the namespace's /* grammar itself — passing the
    # wildcard in doubles it, measured to raise "invalid namespace"). A row
    # means membership; the two measured wire faults mean the opposite; the
    # gate treats everything else as indeterminate.
    def cluster_membership_state
      unless client.respond_to?(:run_wql)
        logger.warn 'The cluster membership read could not run: this fog exposes no WQL query path'
        return :indeterminate
      end

      rows = client.run_wql(CLUSTER_MEMBERSHIP_QUERY, _namespace: CLUSTER_MEMBERSHIP_NAMESPACE)
      if rows.is_a?(Hash) && rows[:name].to_s.strip.present?
        :clustered
      else
        # The measured not-joined machine raises 1359 rather than answering an
        # empty row set; a provider answering nothing, or a nameless row, is unmeasured.
        :indeterminate
      end
    rescue StandardError => e
      arm_a_consistent_wire_error?(e) ? :not_clustered : :indeterminate
    end

    # The faults that read as not-clustered through this query path, as
    # exceptions (WinRMWSManFault 1359, WinRMWMIError 2150858778, or the
    # 2150858752 namespace refusal pinned by its sentence) or as a fog PSError
    # whose captured streams quote the same wire answer — the same answer
    # arriving as command failure. Any other error says nothing about membership.
    def arm_a_consistent_wire_error?(error)
      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWSManFault) &&
         error.fault_code.to_i == WIRE_CODE_CLUSTER_UNAVAILABLE
        return true
      end

      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWMIError)
        return true if error.error_code.to_i == WIRE_CODE_FEATURE_ABSENT
        return namespace_refused?(error.message) && error.error_code.to_i == WIRE_CODE_NAMESPACE_REFUSED
      end

      return false unless error.is_a?(Fog::Hyperv::Errors::PSError)

      streams = "#{error.message}\n#{error.stderr}"
      streams.include?("WSMAN ERROR CODE: #{WIRE_CODE_CLUSTER_UNAVAILABLE}") ||
        streams.include?("WMI ERROR CODE: #{WIRE_CODE_FEATURE_ABSENT}") ||
        (streams.include?("WMI ERROR CODE: #{WIRE_CODE_NAMESPACE_REFUSED}") && namespace_refused?(streams))
    end

    # The WSMan sentence that pins the otherwise-generic WBEM_ERR_FAILED code:
    # the membership query's own namespace does not exist on this machine —
    # there is no cluster provider to have an opinion about.
    def namespace_refused?(text)
      text.to_s.downcase.include?("the cim namespace #{CLUSTER_MEMBERSHIP_NAMESPACE} is invalid")
    end

    # The dual-marker read, executed entirely server-side as one fog command.
    # The ONLY branch that may answer absent is the not-found exception the
    # named primitive raises for a missing path — fog's single PSError and
    # nil-on-empty-stdout replies make exit-code discrimination impossible, so
    # the answer arrives as one JSON token written by typed catches carrying the
    # full exception class. Present and absent are the only answers acted on.
    def marker_state(marker)
      out = client.run_cmd(marker_read_script(marker), _skip_json: true)
      reply = out.stdout.to_s.strip
      return :indeterminate if reply.empty? || reply.length > 1_024

      token = Fog::JSON.decode(reply)
      return :indeterminate unless token.is_a?(Hash)

      result = token['result'].to_s
      logger.debug "The #{marker} marker read answered #{result} (#{sanitize_text(token['type'].to_s)})"
      %w[present absent].include?(result) ? result.to_sym : :indeterminate
    rescue StandardError => e
      # fog raising at all — transport, auth, parse — says nothing.
      logger.warn "The #{marker} marker read did not answer: #{e.class}"
      :indeterminate
    end

    # The script the marker read runs: only MARKER_READS' two constants are
    # interpolated, no user input near it, one command end to end.
    def marker_read_script(marker)
      read = MARKER_READS.fetch(marker)
      probe = [read[:cmdlet], "-LiteralPath '#{read[:path]}'", read[:args], '-ErrorAction Stop'].compact.join(' ')
      <<~MARKER_READ
        $ForemanHypervMarkerRead = try {
          $null = #{probe}
          [pscustomobject]@{ result = 'present'; type = $null }
        } catch [System.Management.Automation.ItemNotFoundException] {
          [pscustomobject]@{ result = 'absent'; type = $_.Exception.GetType().FullName }
        } catch [System.Security.SecurityException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.UnauthorizedAccessException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.IO.IOException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch {
          [pscustomobject]@{ result = 'unreadable'; type = $_.Exception.GetType().FullName }
        }
        $ForemanHypervMarkerRead | ConvertTo-Json -Compress
      MARKER_READ
    end

    # -- the stand-alone destroy gate ---------------------------------------

    # The rule, in the order the measurements state it, every reading made
    # again on this attempt. :standalone (every condition provably met),
    # :clustered (a reported role, a membership row, a present marker, a
    # running cluster service), :indeterminate (denied reads, unparsable
    # tokens, an unknown service state), :not_self (the computer name
    # re-read at destroy time is not the endpoint's own name).
    def standalone_destroy_state(vm)
      # The machine's own reported role, before any gate read: a role is a claim
      # no stand-alone proof can talk anyone out of.
      return :clustered if vm.respond_to?(:clustered?) && vm.clustered?

      case cluster_membership_state
      when :not_clustered
        nil
      when :clustered
        logger.warn 'Refusing to destroy a virtual machine: the endpoint answered a cluster membership row'
        return :clustered
      else
        logger.warn 'Refusing to destroy a virtual machine: the cluster membership read did not answer'
        return :indeterminate
      end

      MARKER_READS.each_key do |marker|
        state = marker_state(marker)
        case state
        when :absent
          next
        when :present
          # Both stores present under a not-clustered membership read is the measured
          # maintenance shape: "not proven stand-alone" is what the gate turns on.
          logger.warn "Refusing to destroy a virtual machine: the #{marker} marker read answered present"
          return :clustered
        else
          logger.warn "Refusing to destroy a virtual machine: the #{marker} marker read answered #{state}"
          return :indeterminate
        end
      end

      case cluster_service_state
      when :standalone
        nil
      when :clustered
        logger.warn 'Refusing to destroy a virtual machine: the cluster-service state read answered joined'
        return :clustered
      else
        logger.warn 'Refusing to destroy a virtual machine: the cluster-service state read did not answer'
        return :indeterminate
      end

      # The destroy-time re-read: the machine is where the endpoint says it is,
      # or this destroy is per-node addressing wearing a UUID.
      return :not_self unless self_rung?(vm)

      :standalone
    end

    # The service-state read as one command, one JSON token — the ClusSvc
    # service probe, its service record, and the cluster directory, each
    # through typed catches over built-in cmdlets only. The acceptance set is
    # measured shapes only; every denied read, unknown status, and malformed
    # token is indeterminate.
    def cluster_service_state
      out = client.run_cmd(cluster_service_read_script, _skip_json: true)
      reply = out.stdout.to_s.strip
      return :indeterminate if reply.empty? || reply.length > 2_048

      token = Fog::JSON.decode(reply)
      return :indeterminate unless token.is_a?(Hash)
      return :indeterminate unless %w[service svc cdir].all? { |leg| token[leg].is_a?(Hash) }

      classify_service_state(
        token['service'],
        service_record: token['svc']['result'].to_s,
        cluster_directory: token['cdir']['result'].to_s
      )
    rescue StandardError => e
      # fog raising at all — transport, auth, parse — says nothing.
      logger.warn "The cluster-service state read did not answer: #{e.class}"
      :indeterminate
    end

    # The accepted shapes over the three legs. The dual markers upstream have
    # already answered absent, so a service that says gone is believed only
    # when its record and directory are gone with it.
    def classify_service_state(svc_probe, service_record:, cluster_directory:)
      case svc_probe['result'].to_s
      when 'present'
        classify_present_service_state(svc_probe, service_record)
      when 'absent'
        return :standalone if service_record == 'absent' && cluster_directory == 'absent'

        logger.warn "Refusing to trust an absent cluster service with the service record #{service_record} " \
                    "and the cluster directory #{cluster_directory}"
        :indeterminate
      else
        logger.warn "The cluster-service state read did not answer: #{sanitize_text(svc_probe['type'].to_s)}"
        :indeterminate
      end
    end

    # A present service: running (or starting) is membership; Stopped is the
    # feature-installed-never-configured shape only beside its service record,
    # and the marker gate above already proved both configured stores gone.
    def classify_present_service_state(svc_probe, service_record)
      status = svc_probe['status'].to_s
      return :clustered if CLUSTER_SERVICE_RUNNING_STATES.any? { |running| status.casecmp(running).zero? }
      return :standalone if status.casecmp('Stopped').zero? && service_record == 'present'

      logger.warn "Refusing to trust a #{sanitize_text(status)} cluster service with " \
                  "the service record answered #{service_record}"
      :indeterminate
    end

    # The script the service-state read runs: three named built-in cmdlets —
    # no Add-Type, no P/Invoke, so CLM/WDAC/AppLocker hosts answer like every
    # other host — typed catches carrying the full exception class on every
    # token, one JSON line. Only the two path constants are interpolated.
    def cluster_service_read_script
      svc = SERVICE_RECORD_READ
      cdir = CLUSTER_DIRECTORY_READ
      <<~CLUSTER_SERVICE_READ
        $ForemanHypervServiceRead = [pscustomobject]@{ service = $null; svc = $null; cdir = $null }
        $ForemanHypervServiceProbe = try {
          $ForemanHypervClusSvc = Get-Service -Name ClusSvc -ErrorAction Stop
          [pscustomobject]@{
            result = 'present'
            status = $ForemanHypervClusSvc.Status.ToString()
            startType = $ForemanHypervClusSvc.StartType.ToString()
            type = $null
          }
        } catch [Microsoft.PowerShell.Commands.ServiceCommandException] {
          [pscustomobject]@{
            result = 'absent'
            status = $null
            startType = $null
            type = $_.Exception.GetType().FullName
          }
        } catch [System.Security.SecurityException] {
          [pscustomobject]@{
            result = 'denied'
            status = $null
            startType = $null
            type = $_.Exception.GetType().FullName
          }
        } catch [System.UnauthorizedAccessException] {
          [pscustomobject]@{
            result = 'denied'
            status = $null
            startType = $null
            type = $_.Exception.GetType().FullName
          }
        } catch {
          [pscustomobject]@{
            result = 'unreadable'
            status = $null
            startType = $null
            type = $_.Exception.GetType().FullName
          }
        }
        $ForemanHypervServiceRead.service = $ForemanHypervServiceProbe
        $ForemanHypervSvc = try {
          $null = #{svc[:cmdlet]} -LiteralPath '#{svc[:path]}' -ErrorAction Stop
          [pscustomobject]@{ result = 'present'; type = $null }
        } catch [System.Management.Automation.ItemNotFoundException] {
          [pscustomobject]@{ result = 'absent'; type = $_.Exception.GetType().FullName }
        } catch [System.Security.SecurityException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.UnauthorizedAccessException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.IO.IOException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch {
          [pscustomobject]@{ result = 'unreadable'; type = $_.Exception.GetType().FullName }
        }
        $ForemanHypervServiceRead.svc = $ForemanHypervSvc
        $ForemanHypervCdir = try {
          $null = #{cdir[:cmdlet]} -LiteralPath '#{cdir[:path]}' -ErrorAction Stop
          [pscustomobject]@{ result = 'present'; type = $null }
        } catch [System.Management.Automation.ItemNotFoundException] {
          [pscustomobject]@{ result = 'absent'; type = $_.Exception.GetType().FullName }
        } catch [System.Security.SecurityException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.UnauthorizedAccessException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch [System.IO.IOException] {
          [pscustomobject]@{ result = 'denied'; type = $_.Exception.GetType().FullName }
        } catch {
          [pscustomobject]@{ result = 'unreadable'; type = $_.Exception.GetType().FullName }
        }
        $ForemanHypervServiceRead.cdir = $ForemanHypervCdir
        $ForemanHypervServiceRead | ConvertTo-Json -Compress
      CLUSTER_SERVICE_READ
    end

    # The self rung: the endpoint's own Get-VMHost name against the machine's
    # computer name, case-insensitively. A name that does not match — or an
    # endpoint that cannot name itself — is refused; per-node addressing is the
    # routed client's business, and this refusal is the shipping state.
    def self_rung?(vm)
      self_rung_name?(vm&.computer_name)
    end

    # The same rung for a name before any model exists (the create path
    # decides which client to build on): case-insensitive equality with the
    # name the endpoint gives itself over Get-VMHost. An endpoint that cannot
    # name itself matches nothing.
    def self_rung_name?(asked)
      asked = asked.to_s.strip
      return false if asked.empty?

      host_name = hypervisor.name.to_s.strip
      return false if host_name.empty?

      asked.casecmp(host_name).zero?
    rescue StandardError => e
      logger.warn "The endpoint could not name itself for the self-check: #{e.class}"
      false
    end

    # The configured endpoint's host, trimmed and downcased — the identity
    # node self-attribution and the gate's self-check compare against. An
    # endpoint that does not parse to a host answers nil, and every caller
    # treats that as "cannot be established".
    def endpoint_host_name
      URI.parse(url.to_s).host.to_s.strip.downcase.presence
    rescue URI::Error
      nil
    end

    # Whether the endpoint answers as a cluster — the ONE answer deciding the
    # TTL and shape of its cluster listings. Asked once per instance; the
    # PROBED verdict is cached for one TTL (cached_cluster_verdict). Measured:
    # fog's Real#supports_clusters? folds EVERY transport error into false, so
    # a single no is not a verdict — a miss re-asks once after the flap pause,
    # a raised hop is not a no, and only an answered verdict is ever stored.
    def cluster_endpoint?
      return @cluster_endpoint if instance_variable_defined?(:@cluster_endpoint)

      cached = cached_cluster_verdict
      unless cached.nil?
        @cluster_endpoint = cached
        return cached
      end

      # When this request started a listing, the probe is already in flight —
      # take that answer instead of asking again. A CONSUMED FAILURE is a
      # could-not-answer, not a no, so this thread asks the endpoint itself
      # (consumed_endpoint_probe) rather than folding to stand-alone.
      probe = consumed_endpoint_probe
      # Fog answers this question with a strict boolean (live or pipelined),
      # so no normalization sits between the answer and the memo.
      answer = probe.nil? ? cluster_probe? : probe
      verdict = answer || cluster_membership_reprobed?
      cache_cluster_verdict(verdict)
      @cluster_endpoint = verdict
    rescue StandardError => e
      # A probe that RAISES on this thread is fog outside its swallow-everything
      # contract: the established words, the established false. The memo records
      # that it came from a raise, so _clusters answers the failed-read nil
      # instead of letting the fold's [] pose as a stand-alone verdict. A
      # raise is never STORED either — an unreadable endpoint is not evidence
      # of stand-alone membership for the next request.
      Rails.logger.warn "Hyper-V cluster support for #{name} could not be read: #{e.message.lines.first}"
      @cluster_probe_raised = true
      @cluster_endpoint = false
    end

    # The stored membership verdict: true, false, or nil for "ask live". The
    # cache object is built from the configured lifetime ALONE — the shared
    # cache method reads the cluster question to choose its lifetime, and
    # this verdict is that question: leaning on it here would recurse. A
    # resource that is not persisted (every unit test) or does not allow
    # caching answers nil, exactly as before the verdict was stored.
    def cached_cluster_verdict
      return nil unless defined?(ComputeResourceCache)

      cluster_verdict_cache.cache_enabled? ? cluster_verdict_cache.read(CLUSTER_VERDICT_CACHE_KEY) : nil
    end

    # Only what the endpoint ANSWERED is stored; a write that fails costs the
    # next request a live ask, never this request its answer.
    def cache_cluster_verdict(verdict)
      return unless defined?(ComputeResourceCache)
      return unless cluster_verdict_cache.cache_enabled?

      cluster_verdict_cache.write(CLUSTER_VERDICT_CACHE_KEY, verdict)
    rescue StandardError => e
      Rails.logger.warn "The Hyper-V membership verdict for #{name} could not be cached: #{e.message.lines.first}"
    end

    def cluster_verdict_cache
      @cluster_verdict_cache ||= ComputeResourceCache.new(
        self,
        cache_duration: (hyperv_cache_ttl_seconds || ForemanHyperv::ClusterInventory::CLUSTER_CACHE_EXPIRY).seconds
      )
    end

    # This request's pipelined probe, or nil for "ask this thread": no
    # pipeline, the probe taken, or a hop that could not answer. A failed hop is
    # named with its own words and dropped to the sequential ask — the operator
    # sees which read failed, and the page still gets the real question.
    def consumed_endpoint_probe
      return nil unless instance_variable_defined?(:@listing_pipeline) && @listing_pipeline

      @listing_pipeline.take_probe
    rescue StandardError => e
      Rails.logger.warn "The pipelined cluster probe for #{name} failed " \
                        "(#{e.class}: #{e.message.to_s.lines.first.to_s.strip}); asking the endpoint directly"
      nil
    end

    # The endpoint's own answer, live: vocabulary first — a fog that
    # cannot answer this question at all is not a fog that can flap —
    # then the probe fog answers by querying the host over the wire.
    def cluster_probe?
      client.respond_to?(:supports_clusters?) && client.supports_clusters?
    end

    # The one re-ask a single no must pass through before it becomes this
    # instance's answer. The pause comes FIRST so the two asks cannot land
    # back-to-back inside one failure window; a fog without the vocabulary is
    # answered without a dial; a re-ask that RAISES rides the outer rescue.
    def cluster_membership_reprobed?
      return false unless client.respond_to?(:supports_clusters?)

      flap_pause
      client.supports_clusters?
    end
  end
end
