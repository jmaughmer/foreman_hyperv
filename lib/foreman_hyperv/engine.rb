# frozen_string_literal: true

# Bundler requires only the gems a Gemfile names, never their dependencies, and
# the eager-loaded actions need ::Actions from foreman-tasks at boot.
require 'foreman-tasks'
require 'foreman_bootdisk'

module ForemanHyperv
  class Engine < ::Rails::Engine
    engine_name 'foreman_hyperv'

    initializer 'foreman_hyperv.register_plugin', :before => :finisher_hook do |app|
      app.reloader.to_prepare do
        Foreman::Plugin.register :foreman_hyperv do
          requires_foreman '>= 3.14'
          path File.expand_path('../..', __dir__) # engine.root; core otherwise takes it from the gemspec
          register_gettext

          compute_resource ForemanHyperv::Hyperv

          # Per-resource settings stored in core's attrs hash (zero schema changes).
          parameter_filter ComputeResource, :url, :user, :password, :hyperv_node_overrides,
                           :hyperv_console_overrides, :hyperv_ca_trust_path, :hyperv_ssl_verify,
                           :hyperv_transport, :hyperv_realm, :hyperv_service,
                           :hyperv_client_cert, :hyperv_client_key, :hyperv_key_pass,
                           :hyperv_clear_key_pass,
                           :hyperv_operation_timeout, :hyperv_receive_timeout,
                           :hyperv_cache_ttl_seconds,
                           :hyperv_vm_name_style,
                           :hyperv_management_mode, :hyperv_scvmm_server,
                           :hyperv_scvmm_port, :hyperv_scvmm_job_timeout

          settings do
            category(:hyperv, N_('Hyper-V')) do
              # New-disk defaults shared by the direct and SCVMM forms.
              setting(:hyperv_default_volume_size,
                      type: :integer,
                      default: 32,
                      full_name: N_('Hyper-V default volume size'),
                      description: N_('Default size for new disks in both direct and SCVMM modes. ' \
                                      'Pairs with the default volume size unit; non-positive values ' \
                                      'fall back to 32.'))
              setting(:hyperv_default_volume_size_unit,
                      type: :string,
                      default: 'GB',
                      collection: proc { { 'MB' => 'MB', 'GB' => 'GB', 'TB' => 'TB' } },
                      full_name: N_('Hyper-V default volume size unit'),
                      description: N_('Unit for the default volume size. MB, GB, or TB is converted ' \
                                      'to binary bytes on the backend.'))

              # Boot-disk transfer settings. Blank defaults keep transfers dormant.
              setting(:hyperv_bootdisk_pull_root,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk pull root'),
                      description: N_('Directory Hyper-V hosts pull generated boot disk ISOs ' \
                                      'from, served by the plugin at /bootdisk-pull/<nonce>.iso ' \
                                      '(created 0711, owner foreman, when missing). On split-' \
                                      'container or multi-node Foreman this directory must be on ' \
                                      'storage every web process can read. Blank keeps boot disk ' \
                                      'transfers dormant: iso_upload refuses before staging.'))
              setting(:hyperv_bootdisk_staging_root,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk staging root'),
                      description: N_('Private directory beside the pull root holding in-flight ' \
                                      'copies and legacy receipts (created 0700, owner foreman, when ' \
                                      'missing; never served). Blank keeps boot disk transfers ' \
                                      'dormant: iso_upload refuses before staging.'))
              setting(:hyperv_bootdisk_pull_base_url,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk pull base URL'),
                      description: N_('Base URL Hyper-V hosts use to reach the boot disk pull ' \
                                      'endpoint (for example https://foreman.example.com). Blank ' \
                                      '(the default) derives the URL from the unattended URL; ' \
                                      'set it when hosts reach Foreman on a different host or ' \
                                      'port than provisioning uses. iso_upload probes the URL ' \
                                      'for TCP reachability before staging; the node\'s own pull ' \
                                      'is the end-to-end proof. Blank with a blank unattended ' \
                                      'URL keeps transfers dormant. A boot disk can hold tokens and ' \
                                      'network settings, and the unattended URL is often http: use ' \
                                      'an https URL here.'))
              setting(:hyperv_bootdisk_async_pull_mb,
                      type: :integer,
                      default: 5,
                      full_name: N_('Hyper-V boot disk async pull threshold (MB)'),
                      description: N_('Boot disk images larger than this many megabytes transfer ' \
                                      'to the host in a background task, so a multi-minute wide-' \
                                      'area-network pull never occupies a build worker; the task ' \
                                      'mounts the image and applies the power step the queue ' \
                                      'deferred once the transfer lands. 0 transfers every boot ' \
                                      'disk image inline.'))
              setting(:hyperv_bootdisk_pull_ca_thumbprint,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk pull CA thumbprint'),
                      description: N_('Optional SHA-256 thumbprint (64 hex digits) of the boot disk ' \
                                      'pull server\'s certificate or of its CA, which the Hyper-V ' \
                                      'host checks before it fetches. Blank (the default) keeps the host\'s ' \
                                      'own certificate validation; a value that is not 64 hex ' \
                                      'digits refuses the transfer before the wire.'))
              setting(:hyperv_bootdisk_allow_http_pull,
                      type: :boolean,
                      default: false,
                      full_name: N_('Allow boot disk pulls over HTTP'),
                      description: N_('HTTPS is enforced by default: Hyper-V hosts fetch boot disks ' \
                                      'only over encrypted HTTPS. A boot disk can hold tokens and ' \
                                      'network settings. Set this to Yes to explicitly opt in to ' \
                                      'unencrypted HTTP pulls. With a CA thumbprint set, HTTP is ' \
                                      'always refused.'))
              setting(:hyperv_keep_session,
                      type: :boolean,
                      default: false,
                      full_name: N_('Hyper-V warm session pool'),
                      description: N_('Keep one idle WinRM session per Foreman process for reuse by ' \
                                      'the next request to the same endpoint (direct, cluster, and ' \
                                      'SCVMM modes alike), so consecutive requests skip authentication ' \
                                      'and module import. Off (the default) closes every session at ' \
                                      'request end. Before enabling, check the WinRS shell ceiling on ' \
                                      'the Hyper-V hosts (winrm get winrm/config/winrs, ' \
                                      'MaxShellsPerUser): the pool holds at most one extra idle ' \
                                      'session per process, whatever the endpoint\'s shape.'))
            end
          end
        end
      end
    end

    initializer 'foreman_hyperv.filter_parameters' do |app|
      app.config.filter_parameters << :hyperv_key_pass unless app.config.filter_parameters.include?(:hyperv_key_pass)
    end

    # Every fog client a request dials is tracked and closed at request end
    # via the executor completion hook, preventing orphaned WinRM shells.
    initializer 'foreman_hyperv.close_fog_clients' do |app|
      app.executor.to_complete { ForemanHyperv::ClientRegistry.close_all }
    end

    assets_to_precompile =
      Dir.chdir(root) do
        Dir['app/assets/{javascripts,stylesheets}/**/*'].select { |f| File.file?(f) }.map do |f|
          f.split(File::SEPARATOR, 4).last
        end
      end

    initializer 'foreman_hyperv.assets.precompile' do |app|
      app.config.assets.precompile += assets_to_precompile
    end

    initializer 'foreman_hyperv.add_rabl_view_path' do
      Rabl.configure do |config|
        config.view_paths << ForemanHyperv::Engine.root.join('app', 'views')
      end
    end

    config.to_prepare do
      # Core owns this permission, so the plugin only adds its two read actions to it.
      viewer = Foreman::AccessControl.permission(:view_compute_resources)
      if viewer
        reads = %w[api/v2/compute_resources/switch_hosts api/v2/compute_resources/scvmm_fabric]
        viewer.actions.concat(reads - viewer.actions)
      end

      console_perm = Foreman::AccessControl.permission(:console_compute_resources_vms)
      if console_perm
        console_actions = %w[api/v2/compute_resources/console_vm]
        console_perm.actions.concat(console_actions - console_perm.actions)
      end

      # The machine page actions, under the core permission that each controller checks.
      {
        create_compute_resources_vms: %w[foreman_hyperv/checkpoints/create],
        destroy_compute_resources_vms: %w[foreman_hyperv/checkpoints/destroy],
        power_compute_resources_vms: %w[foreman_hyperv/checkpoints/revert foreman_hyperv/migrations/create
                                        foreman_hyperv/dvd_drives/attach foreman_hyperv/dvd_drives/eject]
      }.each do |name, pages|
        permission = Foreman::AccessControl.permission(name)
        permission&.actions&.concat(pages - permission.actions)
      end

      require 'fog/hyperv'

      require 'fog/hyperv/compute/models/server'
      Fog::Hyperv::Compute::Server.prepend ::FogExtensions::Hyperv::Server

      require 'fog/hyperv/compute/models/network_adapter'
      Fog::Hyperv::Compute::NetworkAdapter.prepend ::FogExtensions::Hyperv::NetworkAdapter

      require 'fog/hyperv/compute/models/hard_drive'
      Fog::Hyperv::Compute::HardDrive.prepend ::FogExtensions::Hyperv::HardDrive

      Host::Managed.prepend ::ForemanHyperv::HostManagedExtensions
      Host::Managed.include ::ForemanHyperv::BootdiskSeam
      Host::Managed.prepend ::ForemanHyperv::BootdiskLegacySeam if ::ForemanHyperv::BootdiskLegacySeam.needed?

      Foreman::Controller::ConsoleCommon.prepend ::ForemanHyperv::ConsoleRendering \
        if defined?(Foreman::Controller::ConsoleCommon)

      # The power window's contract — core's hard 15 s constructor Timeout — lives in PowerWindow.
      PowerManager::Virt.prepend ::ForemanHyperv::PowerManagerVirtExtension if defined?(PowerManager::Virt)

      # The status window's contract — the Hosts-page badge's timeout — lives in StatusWindow.
      PowerManager::PowerStatus.prepend ::ForemanHyperv::PowerStatusExtension if defined?(PowerManager::PowerStatus)

      begin
        Foreman::ForceSsl.prepend ::ForemanHyperv::ForceSslExtension
      rescue NameError
        nil
      end

      # switch_hosts API: prepend for authorization, include for the action body.
      Api::V2::ComputeResourcesController.prepend Api::V2::ComputeResourcesControllerHyperv
      Api::V2::ComputeResourcesController.include ForemanHyperv::SwitchHostsAction

      Api::V2::InterfacesController.prepend Api::V2::InterfacesControllerHyperv

      # scvmm_fabric API: the same prepend-for-authorization, include-for-body
      # pair; the action module answers a non-SCVMM resource 422, never 500.
      Api::V2::ComputeResourcesController.include ForemanHyperv::ScvmmFabricAction
      Api::V2::ComputeResourcesController.include ForemanHyperv::ConsoleAction
    end
  end
end
