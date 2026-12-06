# frozen_string_literal: true

# hygiene: size-exempt

module ForemanHyperv
  # Endpoint identity: cluster membership, self-identity, and stand-alone
  # eligibility — each read from the host, never from settings.
  # Included into ForemanHyperv::Hyperv; all private.
  module EndpointIdentity
    # WQL query and namespace for the cluster-membership probe, via fog run_wql
    # (which appends /* itself — passing it doubles the wildcard, measured to
    # raise "invalid namespace"). A row means membership.
    CLUSTER_MEMBERSHIP_QUERY = 'SELECT Name FROM MSCluster_Cluster'
    CLUSTER_MEMBERSHIP_NAMESPACE = 'root/mscluster'

    # Wire codes that read as "not clustered" through this query path:
    #   1359          – WSManFault: no cluster provider on a non-joined machine.
    #   2150858778    – WinRMWMIError: MSCluster_* classes absent.
    #   2150858752    – WinRMWMIError: generic WBEM_ERR_FAILED; the namespace-
    #                   rejection sentence is REQUIRED to pin it (the code alone
    #                   says nothing). Any other error is indeterminate.
    WIRE_CODE_CLUSTER_UNAVAILABLE = 1359
    WIRE_CODE_FEATURE_ABSENT = 2_150_858_778
    WIRE_CODE_NAMESPACE_REFUSED = 2_150_858_752

    PARAMS_REGISTRY_READ = {
      cmdlet: 'Get-ItemProperty',
      path: 'HKLM:\SYSTEM\CurrentControlSet\Services\ClusSvc\Parameters'
    }.freeze
    CLUSDB_FILE_READ = {
      cmdlet: 'Get-Content',
      args: '-TotalCount 1',
      path: 'C:\Windows\Cluster\CLUSDB'
    }.freeze

    CLUSTER_SERVICE_RUNNING_STATES = %w[Running StartPending].freeze

    SERVICE_RECORD_READ = {
      cmdlet: 'Get-ItemProperty',
      path: 'HKLM:\SYSTEM\CurrentControlSet\Services\ClusSvc'
    }.freeze
    CLUSTER_DIRECTORY_READ = {
      cmdlet: 'Get-Item',
      path: 'C:\Windows\Cluster'
    }.freeze

    PRE_FLIGHT_LEGS = %w[service svc cdir params clusdb].freeze
    MARKER_LEGS = %w[params clusdb].freeze

    # SafeDestroy's pre-flight checkpoint probe, escaped for its ride inside
    # the compound script's double-quoted PowerShell strings.
    CHECKPOINT_PROBE_SCRIPT = ForemanHyperv::SafeDestroy::CHECKPOINT_PREFLIGHT_SCRIPT.gsub('"') { '\"' }
    CHECKPOINT_GUID_PATTERN = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/i

    # One fact, two verbs: a machine on another computer is unreachable until
    # per-node addressing lands. Create and destroy share the fact; the verb and
    # the aftermath differ.
    SELF_RUNG_REFUSAL =
      N_('%{doing} a virtual machine on a computer other than this compute ' \
         'resource’s own endpoint needs per-node addressing: the name the endpoint ' \
         'gives itself did not match, and no node→endpoint override and no cluster ' \
         'address read routed the target. Nothing %{aftermath}.')
    SELF_RUNG_CREATE = { doing: 'Creating', aftermath: 'was asked of the host and nothing was created' }.freeze
    SELF_RUNG_DESTROY = { doing: 'Destroying', aftermath: 'was stopped and nothing was deleted' }.freeze

    private

    def cluster_membership_state
      rows = client.run_wql(CLUSTER_MEMBERSHIP_QUERY, _namespace: CLUSTER_MEMBERSHIP_NAMESPACE)
      if rows.is_a?(Hash) && rows[:name].to_s.strip.present?
        :clustered
      else
        :indeterminate
      end
    rescue StandardError => e
      arm_a_consistent_wire_error?(e) ? :not_clustered : :indeterminate
    end

    def arm_a_consistent_wire_error?(error)
      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWSManFault) &&
         error.fault_code.to_i == WIRE_CODE_CLUSTER_UNAVAILABLE
        return true
      end

      if defined?(::WinRM) && error.is_a?(::WinRM::WinRMWMIError)
        return true if error.error_code.to_i == WIRE_CODE_FEATURE_ABSENT

        return namespace_refused?(error.message) && error.error_code.to_i == WIRE_CODE_NAMESPACE_REFUSED
      end

      false
    end

    def namespace_refused?(text)
      text.to_s.downcase.include?("the cim namespace #{CLUSTER_MEMBERSHIP_NAMESPACE} is invalid")
    end

    # Returns :standalone, :clustered, :indeterminate, or :not_self.
    def standalone_destroy_state(vm)
      return :clustered if vm.clustered?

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

      case cluster_service_state(vm_id: vm.id)
      when :standalone
        nil
      when :clustered
        logger.warn 'Refusing to destroy a virtual machine: the combined pre-flight answered joined'
        return :clustered
      else
        logger.warn 'Refusing to destroy a virtual machine: the combined pre-flight did not answer'
        return :indeterminate
      end

      return :not_self unless self_rung?(vm)

      :standalone
    end

    # One combined pre-flight: markers, service, directory, and optionally
    # the checkpoint chain. Accepts measured shapes only; every denied read,
    # unknown status, or malformed token is indeterminate.
    def cluster_service_state(vm_id: nil)
      token = combined_pre_flight_token(vm_id)
      return :indeterminate if token.nil?

      cache_checkpoint_verdict(vm_id, token)

      markers = markers_verdict(token)
      return markers unless markers.nil?

      classify_service_state(token['service'],
                             service_record: token['svc']['result'].to_s,
                             cluster_directory: token['cdir']['result'].to_s)
    end

    # The one reply's JSON, or nil for "did not answer".
    def combined_pre_flight_token(vm_id)
      out = client.run_cmd(cluster_service_read_script(vm_id: vm_id), _skip_json: true)
      reply = out.stdout.to_s.strip
      return nil if reply.empty? || reply.length > 4_096

      token = Fog::JSON.decode(reply)
      return nil unless token.is_a?(Hash)
      return nil unless PRE_FLIGHT_LEGS.all? { |leg| token[leg].is_a?(Hash) }

      token
    rescue StandardError => e
      logger.warn "The cluster classification pre-flight did not answer: #{e.class}"
      nil
    end

    # Only 'absent' passes for both markers; 'present' is clustered; anything
    # else is indeterminate.
    def markers_verdict(token)
      MARKER_LEGS.each do |marker|
        result = token[marker]['result'].to_s
        next if result == 'absent'

        if result == 'present'
          logger.warn "Refusing to destroy a virtual machine: the #{marker} marker read answered present"
          return :clustered
        end

        logger.warn "Refusing to destroy a virtual machine: the #{marker} marker read answered #{result}"
        return :indeterminate
      end
      nil
    end

    def cache_checkpoint_verdict(vm_id, token)
      # The script bag pre-declares checkpoints, so a no-vm_id pre-flight
      # answers null; null rides the same road as an absent key — the live
      # fallback probe owns the chain question then.
      return if vm_id.blank? || token['checkpoints'].nil?

      answer = token['checkpoints'].to_s
      verdict = if answer == 'ABSENT'
                  :absent
                elsif answer.start_with?('PRESENT:')
                  :present
                else
                  :unknown
                end
      @preflight_checkpoints = { vm_id.to_s => verdict }
    end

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

    def classify_present_service_state(svc_probe, service_record)
      status = svc_probe['status'].to_s
      return :clustered if CLUSTER_SERVICE_RUNNING_STATES.any? { |running| status.casecmp(running).zero? }
      return :standalone if status.casecmp('Stopped').zero? && service_record == 'present'

      logger.warn "Refusing to trust a #{sanitize_text(status)} cluster service with " \
                  "the service record answered #{service_record}"
      :indeterminate
    end

    # Built-in cmdlets only (CLM/WDAC-safe); one JSON line per round trip.
    # Only path constants and a GUID-validated machine id are interpolated.
    # One verb is one script: the heredoc IS the method body; splitting it would split the AST gate's proof.
    # rubocop:disable-next Metrics/MethodLength
    def cluster_service_read_script(vm_id: nil)
      checkpoint_line = checkpoint_probe_line(vm_id)
      <<~CLUSTER_SERVICE_READ
        function Read-ForemanHypervProbe {
          param([scriptblock]$Probe)
          try {
            $null = & $Probe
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
        }
        # PS comment kept in the script: this bag gains a leg property ONLY
        # through pre-declaration — assigning a property absent from a fixed
        # pscustomobject is a runtime failure that parses clean and passes
        # every fake, and it only ever speaks on a real host (measured).
        $ForemanHypervServiceRead = [pscustomobject]@{ service = $null; svc = $null; cdir = $null; params = $null; clusdb = $null; checkpoints = $null }
        $ForemanHypervServiceRead.service = try {
          $ForemanHypervClusSvc = Get-Service -Name ClusSvc -ErrorAction Stop
          [pscustomobject]@{
            result = 'present'
            status = $ForemanHypervClusSvc.Status.ToString()
            type = $null
          }
        } catch [Microsoft.PowerShell.Commands.ServiceCommandException] {
          [pscustomobject]@{ result = 'absent'; status = $null; type = $_.Exception.GetType().FullName }
        } catch [System.Security.SecurityException] {
          [pscustomobject]@{ result = 'denied'; status = $null; type = $_.Exception.GetType().FullName }
        } catch [System.UnauthorizedAccessException] {
          [pscustomobject]@{ result = 'denied'; status = $null; type = $_.Exception.GetType().FullName }
        } catch {
          [pscustomobject]@{ result = 'unreadable'; status = $null; type = $_.Exception.GetType().FullName }
        }
        $ForemanHypervServiceRead.svc = #{probe_call(SERVICE_RECORD_READ)}
        $ForemanHypervServiceRead.cdir = #{probe_call(CLUSTER_DIRECTORY_READ)}
        $ForemanHypervServiceRead.params = #{probe_call(PARAMS_REGISTRY_READ)}
        $ForemanHypervServiceRead.clusdb = #{probe_call(CLUSDB_FILE_READ)}
        #{checkpoint_line}
        $ForemanHypervServiceRead | ConvertTo-Json -Compress
      CLUSTER_SERVICE_READ
    end

    def probe_call(read)
      probe = [read[:cmdlet], "-LiteralPath '#{read[:path]}'", read[:args], '-ErrorAction Stop'].compact.join(' ')
      "Read-ForemanHypervProbe -Probe { #{probe} }"
    end

    def checkpoint_probe_line(vm_id)
      return nil if vm_id.blank?
      return nil unless vm_id.to_s.match?(CHECKPOINT_GUID_PATTERN)

      quoted = Fog::Hyperv::Utils::PsQuote.quote(vm_id.to_s)
      "$ForemanHypervServiceRead.checkpoints = #{format(CHECKPOINT_PROBE_SCRIPT, id: quoted)}"
    end

    def self_rung?(vm)
      self_rung_name?(vm&.computer_name)
    end

    def self_rung_name?(asked)
      asked = asked.to_s.strip
      return false if asked.empty?

      host_name = hypervisor.name.to_s.strip
      return true if host_name.present? && asked.casecmp(host_name).zero?
      # The placement gate accepts URI(url).host beside the endpoint's own
      # name, and a standalone endpoint's URL is its identity too: the FQDN
      # of its own URL stays on the self rung instead of entering cluster
      # discovery a standalone host cannot answer.
      return endpoint_serves_node?(asked) unless cluster_endpoint?

      false
    rescue StandardError => e
      logger.warn "The endpoint could not name itself for the self-check: #{e.class}"
      false
    end

    def endpoint_host_name
      URI.parse(url.to_s).host.to_s.strip.downcase.presence
    rescue URI::Error
      nil
    end

    # Tri-state: fog's supports_clusters? returns true/false (confident) or nil
    # (indeterminate). nil never caches and sets @cluster_probe_raised so the
    # listing never serves a fold as a stand-alone verdict.
    def cluster_endpoint?
      return @cluster_endpoint if instance_variable_defined?(:@cluster_endpoint)

      cached = cached_cluster_verdict
      unless cached.nil?
        @cluster_endpoint = cached
        return cached
      end

      probe = consumed_endpoint_probe
      answer = probe.nil? ? cluster_probe? : probe

      if answer.nil?
        @cluster_probe_raised = true
        @cluster_endpoint = false
      else
        cache_cluster_verdict(answer)
        @cluster_endpoint = answer
      end
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster support for #{name} could not be read: #{e.message.lines.first}"
      @cluster_probe_raised = true
      @cluster_endpoint = false
    end

    def cached_cluster_verdict
      cluster_verdict_cache.cache_enabled? ? cluster_verdict_cache.read(cluster_verdict_cache_key) : nil
    end

    def cache_cluster_verdict(verdict)
      return unless cluster_verdict_cache.cache_enabled?

      cluster_verdict_cache.write(cluster_verdict_cache_key, verdict)
    rescue StandardError => e
      Rails.logger.warn "The Hyper-V membership verdict for #{name} could not be cached: #{e.message.lines.first}"
    end

    # The verdict rides the connection fingerprint: a credential or endpoint
    # edit must not be served the previous connection's membership answer.
    def cluster_verdict_cache_key
      :"hyperv_cluster_verdict-#{connection_fingerprint}"
    end

    def cluster_verdict_cache
      @cluster_verdict_cache ||= ForemanHyperv::ShortLivedCache.new(
        self,
        entry_duration: (hyperv_cache_ttl_seconds || ForemanHyperv::ClusterInventory::CLUSTER_CACHE_EXPIRY).seconds
      )
    end

    # Pipelined probe if available and not yet consumed, else nil ("ask live").
    def consumed_endpoint_probe
      return nil unless instance_variable_defined?(:@listing_pipeline) && @listing_pipeline

      ForemanHyperv::LaneTake.take(name, 'cluster probe', 'asking the endpoint directly') do
        @listing_pipeline.take_probe
      end
    end

    def cluster_probe?
      client.supports_clusters?
    end
  end
end
