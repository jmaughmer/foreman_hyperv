# frozen_string_literal: true

module ForemanHyperv
  # What the endpoint actually is, read from the host rather than from settings.
  #
  # Whether this endpoint sits on a cluster, which name the host gives itself, and
  # whether the machine a page wants lives on the machine the endpoint dials — all
  # of it is a read, and every read here has its own measured set of answers and
  # wire faults. A cluster service that is not configured, a feature absent on
  # this OS version, and a marker that answers "no cluster" for a host
  # mid-transition are three different verdicts. The indeterminate ones are never
  # allowed to read as stand-alone, because stand-alone is the answer that
  # licenses deleting a disk.
  #
  # Included into ForemanHyperv::Hyperv; everything here stays private on the
  # model, including the gate the destroy ladder asks.
  module EndpointIdentity




    private

    # arm (a): the cluster membership read is one minimal-property WQL
    # query against the cluster's own namespace — the same fog run_wql path
    # supports_clusters? uses (which appends the `/*` grammar itself), pinned
    # by red test to this exact query string and namespace.
    CLUSTER_MEMBERSHIP_QUERY = 'SELECT Name FROM MSCluster_Cluster'
    CLUSTER_MEMBERSHIP_NAMESPACE = 'root/mscluster'

    # The two wire answers that read, through this exact query path, as
    # "not clustered", both measured on the lab node through the fog wire:
    # WSMAN 1359 (the cluster WMI provider has nothing to answer with on a
    # machine not joined to a cluster — nested ProviderFault, WsmWmiPl.dll)
    # and WMI 2150858778 (the MSCluster_* classes themselves are absent —
    # the failover-cluster feature is not installed). Anything else — the
    # auth and transport failures that say nothing about membership
    # included — is indeterminate.
    WIRE_CODE_CLUSTER_UNAVAILABLE = 1359
    WIRE_CODE_FEATURE_ABSENT = 2_150_858_778

    # The dual configured-marker, with the primitive each is read with
    # (measured paths). The primitive
    # is NAMED = OPEN/READ, never a metadata or existence check: the registry
    # key is opened and its values enumerated (Get-ItemProperty, whose
    # measured missing-key answer is ItemNotFoundException), and the file is
    # opened and its first line read (Get-Content — Get-Item would answer
    # from the directory entry and never open a file an ACL denies to us,
    # which is exactly what row (v) has to be able to see fail).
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

    # The belt-and-braces cluster-service state read. GetNodeClusterState
    # (clusapi.dll) — the enum is MS Learn fetched 2026-11-19 and every value
    # this gate acts on is a measured lab cell (measured twice):
    # a healthy member reads 19, a stopped-joined one 3, and joined-and-Disabled
    # 1 — BYTE-IDENTICAL to never-joined, which is why the dual markers, not
    # this read, carry the maintenance refusal (the rule's own honest role
    # statement). 0 means "no cluster service or config", not "feature absent":
    # a feature-absent host and a registration-destroyed one read it alike, and
    # the mid-removal cell answered rc=2 — which is why rc≠0 and a raising
    # P/Invoke are ALWAYS indeterminate, never a feature-absent reading.
    # Hosts that block Add-Type (Constrained Language Mode, WDAC, AppLocker)
    # read indeterminate PERMANENTLY, so standalone destroy never unlocks on
    # them — the accepted availability trade, with a manual runbook in
    # docs/RUNBOOK.md.
    CLUSAPI_NO_CLUSTER_SERVICE = 0
    CLUSAPI_NOT_CONFIGURED = 1
    CLUSAPI_NOT_RUNNING = 3
    CLUSAPI_RUNNING = 19

    # The two stores the state-0 branch additionally asks about, read with the
    # same named-primitive discipline as the markers: the service record is
    # what the lab measured it as — the ClusSvc service key itself, opened with
    # the primitive whose not-found answer row (v) measured — and the cluster
    # directory is read the same way but is NOT a configured-marker: an evicted
    # node keeps it as an empty husk and a feature install recreates it empty
    # (twice measured), so the gate consults it only where the rule
    # names it, beside a missing service record.
    SERVICE_RECORD_READ = {
      cmdlet: 'Get-ItemProperty',
      path: 'HKLM:\SYSTEM\CurrentControlSet\Services\ClusSvc'
    }.freeze
    CLUSTER_DIRECTORY_READ = {
      cmdlet: 'Get-Item',
      path: 'C:\Windows\Cluster'
    }.freeze
    # The reviewed P/Invoke definition, carried as a constant so the script
    # built further below never breaks the length rule. Nothing else reaches
    # it; it sits with the two reads it belongs to, not in the private
    # section (Lint/UselessConstantScoping).
    CLUSTER_API_SIGNATURE = '[DllImport("clusapi.dll", CharSet=CharSet.Unicode, SetLastError=true)] ' \
                            'public static extern int GetNodeClusterState(' \
                            'string pszNodeName, out uint pdwClusterState);'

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

    validates :url, :user, :password, presence: true
    validate :hyperv_node_overrides_shape
    validate :hyperv_ca_trust_path_shape
    validate :hyperv_transport_choice
    validate :hyperv_transport_identities
    validate :hyperv_wire_waits
    validate :hyperv_cache_ttl
    after_validation :validate_connectivity unless Rails.env.test?

    # -- the stand-alone create gate -----------------------------------

    # arm (a): one minimal-property WQL read of the cluster itself, on the
    # compute resource's own endpoint, through fog's run_wql (which appends
    # the namespace's `/*` grammar itself — passing the wildcard in here would
    # double it, a shape measured to raise "invalid namespace" instead of
    # answering). A row means membership; the two measured wire faults mean
    # the opposite; everything else — auth failures, transport errors, a
    # provider that answers with no row at all — says nothing, and the gate
    # everything that says nothing indeterminate.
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
    # empty row set; a provider that answers with nothing, or with a row
    # that carries no name, is a shape that has not been measured.
        :indeterminate
      end
    rescue StandardError => e
      arm_a_consistent_wire_error?(e) ? :not_clustered : :indeterminate
    end

    # The two faults that read as not-clustered through this exact query path,
    # as exceptions (WinRMWSManFault 1359, WinRMWMIError 2150858778) or as the
    # same reading one layer up — a fog PSError whose captured streams quote
    # one of the two wire codes is the machine's answer arriving as a command
    # failure rather than a transport exception, and it is the same answer.
    # Any other error, PSError included, is not an answer about membership.
    def arm_a_consistent_wire_error?(error)
      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWSManFault) &&
         error.fault_code.to_i == WIRE_CODE_CLUSTER_UNAVAILABLE
        return true
      end

      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWMIError) &&
         error.error_code.to_i == WIRE_CODE_FEATURE_ABSENT
        return true
      end

      return false unless error.is_a?(Fog::Hyperv::Errors::PSError)

      streams = "#{error.message}\n#{error.stderr}"
      streams.include?("WSMAN ERROR CODE: #{WIRE_CODE_CLUSTER_UNAVAILABLE}") ||
        streams.include?("WMI ERROR CODE: #{WIRE_CODE_FEATURE_ABSENT}")
    end

    # The dual-marker read, executed entirely server-side as one fog command.
    # The ONLY branch that may answer absent is the not-found exception the
    # named primitive raises for a missing path (fog's single PSError and
    # its nil-on-empty-stdout replies make plugin-side discrimination from an
    # exit code impossible, so the machine's answer arrives as one JSON token
    # written by typed catches). The full exception class name rides the token
    # so the gate's arms can assert the exact per-marker shape the
    # measurement names. present and absent are the only answers the gate
    # acts on; denied — a read the machine refused, of any class the
    # measurement expects under a
    # deny — and unreadable (every other exception) read as indeterminate, and
    # so does anything short of a well-formed token, empty stdout included.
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

    # The script the marker read runs. Only the two constants in MARKER_READS
    # are interpolated — no user input is anywhere near it, and the whole read
    # is one command: open/read, five typed catches, one JSON line.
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

    # The rule, in the order the measurements state it, and every
    # reading is made again on this attempt — there is nothing to configure,
    # nothing is cached, and nothing from an earlier attempt is remembered.
    # The answers it gives::standalone (every condition provably met),
    #:clustered (any reading that makes this a cluster compute resource by
    # the definition — a reported role, a membership row, a present marker, a
    # joined or maintenance service state),:indeterminate (anything that says
    # nothing: denied reads, unparsable tokens, rc≠0, a raising P/Invoke), and
    #:not_self (the machine's computer name re-read at destroy time is not
    # the name the endpoint gives itself — per-node addressing is the routed
    # client's business, not this endpoint's).
    def standalone_destroy_state(vm)
    # The machine's own reported role, before any gate read: a role is a
    # claim on config and disks no stand-alone proof can talk anyone out of.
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
    # Both stores present under a not-clustered membership read is the
    # measured maintenance shape: "not proven stand-alone" is
    # exactly what the definition of a cluster compute resource turns on.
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

    # The destroy-time re-read: the machine is where the
    # endpoint says it is, or the destroy is per-node addressing wearing a
    # UUID.
      return :not_self unless self_rung?(vm)

      :standalone
    end

    # The clusapi leg, read entirely server-side as one command answering one
    # JSON token: the P/Invoke's rc and state, the service record's answer and
    # the cluster directory's answer — each through typed catches, so absent is
    # only ever the measured not-found exception (the same discipline and
    # the same catch table as the marker read). The acceptance set is measured
    # shapes only: state 1 with the service record present (never-joined,
    # measured), and state 0 with the service record AND the cluster
    # directory also answering not-found — the gone-everywhere branch, where
    # already read PARAMS and CLUSDB not-found, so all three stores are gone.
    # State 1 beside a missing record, and state 0 under a present
    # record, are shapes no measurement produced — they read indeterminate, and
    # so does every rc≠0 and every raising call.
    def cluster_service_state
      out = client.run_cmd(cluster_service_read_script, _skip_json: true)
      reply = out.stdout.to_s.strip
      return :indeterminate if reply.empty? || reply.length > 2_048

      token = Fog::JSON.decode(reply)
      return :indeterminate unless token.is_a?(Hash)
      return :indeterminate unless %w[clusapi svc cdir].all? { |leg| token[leg].is_a?(Hash) }

      clusapi = token['clusapi']
      unless clusapi['result'].to_s == 'ok' && clusapi['rc'].is_a?(Integer) && clusapi['state'].is_a?(Integer)
        logger.warn "The cluster-service state read did not answer: #{sanitize_text(clusapi['type'].to_s)}"
        return :indeterminate
      end
      return :indeterminate unless clusapi['rc'].zero?

      service_record = token['svc']['result'].to_s
      case clusapi['state']
      when CLUSAPI_RUNNING, CLUSAPI_NOT_RUNNING
        :clustered
      when CLUSAPI_NOT_CONFIGURED
    # clusapi=1 beside a service record that is not present is not a cell
    # measurement ever produced, and it is named indeterminate.
        return :standalone if service_record == 'present'

        logger.warn "Refusing to trust clusapi=1 with the service record answered #{service_record}"
        :indeterminate
      when CLUSAPI_NO_CLUSTER_SERVICE
    # The 0 means "no cluster service or config" (measured): accepted, as
    # the rule argues, exactly when every store says gone — the markers above,
    # the service record here, and the cluster directory here. Anything
    # else under a 0, including the never-measured record-present shape,
    # says nothing.
        cluster_directory = token['cdir']['result'].to_s
        return :standalone if service_record == 'absent' && cluster_directory == 'absent'

        logger.warn "Refusing to trust clusapi=0 with the service record #{service_record} " \
                    "and the cluster directory #{cluster_directory}"
        :indeterminate
      else
        :indeterminate
      end
    rescue StandardError => e
    # fog raising at all — transport, auth, parse — says nothing.
      logger.warn "The cluster-service state read did not answer: #{e.class}"
      :indeterminate
    end

    # The script the service-state read runs. Three named primitives, typed
    # catches carrying the full exception class on every token, one JSON line:
    # the P/Invoke under its own type guard (a warm runspace already knows the
    # type), the service registry key opened with the same primitive whose
    # not-found answer row (v) measured for the PARAMS marker, and the cluster
    # directory opened with Get-Item. Only the two path constants and the
    # reviewed P/Invoke definition are interpolated — no user input is anywhere
    # near it, and the whole read is one command.
    def cluster_service_read_script
      svc = SERVICE_RECORD_READ
      cdir = CLUSTER_DIRECTORY_READ
      <<~CLUSTER_SERVICE_READ
        $ForemanHypervServiceRead = [pscustomobject]@{ clusapi = $null; svc = $null; cdir = $null }
        $ForemanHypervCluster = [pscustomobject]@{ result = 'error'; rc = $null; state = $null; type = $null }
        try {
          if (-not ('ForemanHyperv.ClusterApi' -as [type])) {
            Add-Type -Namespace ForemanHyperv -Name ClusterApi -ErrorAction Stop `
              -MemberDefinition '#{CLUSTER_API_SIGNATURE}'
          }
          $ForemanHypervState = [uint32]0
          $ForemanHypervRc = [ForemanHyperv.ClusterApi]::GetNodeClusterState($null, [ref]$ForemanHypervState)
          $ForemanHypervCluster.result = 'ok'
          $ForemanHypervCluster.rc = $ForemanHypervRc
          $ForemanHypervCluster.state = $ForemanHypervState
        } catch {
          $ForemanHypervCluster.type = $_.Exception.GetType().FullName
        }
        $ForemanHypervServiceRead.clusapi = $ForemanHypervCluster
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
    # endpoint that cannot name itself — is refused: per-node addressing is
    # 's, and "fail-closed until " lives here until that PR lands
    # (the pre-registered shipping state, not an oversight).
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

    # Whether the endpoint answers as a cluster — the ONE answer that
    # decides both how long this resource's cluster listings live (the
    # cache method's duration pick) and what shape they hold. Asked once
    # and remembered: fog asks the host every time, and every cache key
    # would otherwise ask with it.
    # But (measured): a SINGLE no is not a verdict. fog's
    # Real#supports_clusters? rescues every transport error into false,
    # so one flap used to memoize the stand-alone answer for the whole
    # instance — and with it core's 3-hour cache duration and an empty
    # cluster listing (measured live: a flapped gate wrote [] under the
    # clusters key with expires_in 180.minutes). A no — live or pipelined
    # — is re-asked ONCE after the established flap pause; a hop that
    # RAISED is not a no at all (consumed_endpoint_probe) and the live ask
    # that replaces it is treated the same way; a yes is accepted at once.
    # A flap that lasts THROUGH the re-ask is two consistent answers and
    # becomes the verdict, exactly the rule set for the role index.
    # Out of this gate's scope and recorded so (review measured, brief D6
    # family): endpoint_cluster above still asks its own, unconfirmed
    # supports_clusters? — that answer names the cache KEY and picks the
    # branch for the hypervisor listing's shape; a flap there degrades
    # that listing's shape, whose LIFETIME this gate now sets from its
    # answer — confirmed across the pause, or the established raise-fold
    # (this method's rescue), which is deliberately not called a verdict.
    def cluster_endpoint?
      return @cluster_endpoint if instance_variable_defined?(:@cluster_endpoint)

    # When this request started a listing, the probe is already
    # in flight — take that answer instead of asking again. 
    # changed what a CONSUMED FAILURE does: it is a could-not-answer,
    # not a no, so this thread asks the endpoint itself (consumed_
    # endpoint_probe) rather than folding to stand-alone — which is the
    # sequential read this gate degrades to with no pipeline anyway.
      probe = consumed_endpoint_probe
    # Fog answers this question with a strict boolean (live or pipelined),
    # so no normalization sits between the answer and the memo.
      answer = probe.nil? ? cluster_probe : probe
      @cluster_endpoint = answer || cluster_membership_reprobed?
    rescue StandardError => e
    # A probe that RAISES on this thread is fog outside its swallow-
    # everything contract: the established words, the established false.
    # The memo now also RECORDS that it came from a
    # raise, so _clusters answers the failed-read nil for this instance
    # instead of letting the fold's [] pose as a stand-alone verdict in
    # the cache — the raise door is an exposure here too.
      Rails.logger.warn "Hyper-V cluster support for #{name} could not be read: #{e.message.lines.first}"
      @cluster_probe_raised = true
      @cluster_endpoint = false
    end

    # This request's pipelined probe, or nil for "ask this thread": no
    # pipeline, the probe already taken, or — — a probe hop that
    # could not answer. A failed hop is named with its own words and
    # dropped to the sequential ask, in the style of take_pipelined_role_
    # read above the lanes: the operator sees which read failed, and the
    # page still gets the real question.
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
    def cluster_probe
      client.respond_to?(:supports_clusters?) && client.supports_clusters?
    end

    # The one re-ask a single no must pass through before it
    # becomes this instance's answer. The pause comes FIRST so the two
    # asks cannot land back-to-back inside one failure window (the false
    # being re-asked was just taken); a fog without the vocabulary is
    # answered without a dial; a re-ask that RAISES rides the outer
    # rescue, whose answer and words are unchanged.
    def cluster_membership_reprobed?
      return false unless client.respond_to?(:supports_clusters?)

      flap_pause
      client.supports_clusters?
    end
  end
end
