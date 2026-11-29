# frozen_string_literal: true

module ForemanHyperv
  class Engine < ::Rails::Engine
    engine_name 'foreman_hyperv'
    # config.autoload_paths += Dir["#{config.root}/app/models/concerns"]

    initializer 'foreman_hyperv.register_plugin', :before => :finisher_hook do |app|
      app.reloader.to_prepare do
        Foreman::Plugin.register :foreman_hyperv do
          requires_foreman '>= 3.14'
          path File.expand_path('../..', __dir__) # engine.root; core otherwise takes it from the gemspec
          register_gettext

          compute_resource ForemanHyperv::Hyperv

          # The plugin's per-resource settings all live in core's attrs hash
          # (zero schema changes); these are the names the form, the API and
          # the validators share. The node→endpoint override map, the CA file
          # hardened compositions verify against, and the deliberate
          # certificate-verification opt-out were the first three; the
          # transport pin, its identities, the wire waits and the listing
          # lifetime joined them as the attrs store they were always meant to
          # live in.
          parameter_filter ComputeResource, :url, :user, :password, :hyperv_node_overrides,
                           :hyperv_ca_trust_path, :hyperv_ssl_verify,
                           :hyperv_transport, :hyperv_realm, :hyperv_service,
                           :hyperv_client_cert, :hyperv_client_key, :hyperv_key_pass,
                           :hyperv_operation_timeout, :hyperv_receive_timeout,
                           :hyperv_cache_ttl_seconds

          settings do
            category(:hyperv, N_('Hyper-V')) do
              # bootdisk PR-3: the two roots the pull endpoint rides (plan v10
              # Decision 2). DEFAULT BLANK — an unset pair is the documented
              # dormant state the store refuses with (iso_* steps answer
              # before writing a byte), so enabling the shelf is a deliberate
              # operator act: set both roots AND install the shipped Apache
              # snippet (config/apache/foreman-bootdisk-pull.conf; the
              # installer purges the drop-in dirs — measured 2026-11-24 — so
              # the copy is an explicit act, re-applied after every installer
              # run). Nothing reads these at boot: the store resolves them
              # per operation, so a fresh install boots and migrates before
              # any of this exists (the PLG-34 initializer lesson). Named
              # hyperv_bootdisk_*, not bootdisk_*: settings share ONE flat
              # namespace, foreman_bootdisk already owns bootdisk_* (24.1.0
              # registers bootdisk_ipxe_dir through bootdisk_allowed_types —
              # measured), a future upstream collision would crash boot on a
              # duplicate registration, and the plugin's own convention is the
              # hyperv_ prefix (every setting this plugin registers carries it).
              setting(:hyperv_bootdisk_pull_root,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk pull root'),
                      description: N_('Directory Apache serves at /bootdisk-pull for Hyper-V hosts ' \
                                      'to pull generated boot disk ISOs over HTTP (created 0711, ' \
                                      'owner foreman, when missing). Must match the Alias target of ' \
                                      'the foreman-bootdisk-pull.conf snippet — iso_upload checks the ' \
                                      'installed drop-in against this value and refuses before ' \
                                      'staging on a mismatch — and the installer removes that ' \
                                      'drop-in, so re-copy it after every installer run. Blank keeps ' \
                                      'boot disk transfers dormant: iso_upload refuses before ' \
                                      'staging.'))
              setting(:hyperv_bootdisk_staging_root,
                      type: :string,
                      default: '',
                      full_name: N_('Hyper-V boot disk staging root'),
                      description: N_('Private directory beside the pull root holding in-flight ' \
                                      'copies and sidecars (created 0700, owner foreman, when ' \
                                      'missing; never served by Apache). Blank keeps boot disk ' \
                                      'transfers dormant: iso_upload refuses before staging.'))
            end
          end
        end
      end
    end

    # Add any db migrations. Without this the app's own maintenance check sees
    # the plugin's pending migrations through the plugin registry, while
    # foreman-rake db:migrate — which walks app.config.paths — never finds
    # them, and the install is stuck: the pattern is verbatim from
    # foreman_remote_execution's engine on the same Foreman.
    initializer 'foreman_hyperv.load_app_instance_data' do |app|
      ForemanHyperv::Engine.paths['db/migrate'].existent.each do |path|
        app.config.paths['db/migrate'] << path
      end
    end

    assets_to_precompile =
      Dir.chdir(root) do
        Dir['app/assets/{javascripts,stylesheets}/**/*'].map do |f|
          f.split(File::SEPARATOR, 4).last
        end
      end

    initializer 'foreman_hyperv.assets.precompile' do |app|
      app.config.assets.precompile += assets_to_precompile
    end

    initializer 'foreman_hyperv.configure_assets', group: :assets do
      SETTINGS[:foreman_hyperv] = { assets: { precompile: assets_to_precompile } }
    end

    initializer 'foreman_hyperv.add_rabl_view_path' do
      Rabl.configure do |config|
        config.view_paths << ForemanHyperv::Engine.root.join('app', 'views')
      end
    end

    config.to_prepare do
      require 'fog/hyperv'

      require 'fog/hyperv/compute/models/server'
      Fog::Hyperv::Compute::Server.prepend ::FogExtensions::Hyperv::Server

      require 'fog/hyperv/compute/models/network_adapter'
      Fog::Hyperv::Compute::NetworkAdapter.prepend ::FogExtensions::Hyperv::NetworkAdapter

      require 'fog/hyperv/compute/models/hard_drive'
      Fog::Hyperv::Compute::HardDrive.prepend ::FogExtensions::Hyperv::HardDrive

      Host::Managed.prepend ::ForemanHyperv::HostManagedExtensions
      # bootdisk PR-5: the Host::Managed-side seam — Decision 1's payload-
      # staleness guard. INCLUDED, not prepended: this is an
      # ActiveSupport::Concern whose `included do validate ... end` hook only
      # fires through append_features (a probe against the booted app proved
      # the prepend path left the callback UNregistered while the module sat
      # silently in the ancestor chain). include is also the honest shape:
      # the concern only ADDS methods — unlike HostManagedExtensions above,
      # it overrides no core method, so it needs no precedence.
      Host::Managed.include ::ForemanHyperv::BootdiskSeam

      # PLG-59: the plugin's first API endpoint (config/routes.rb), served by
      # an action bolted onto CORE's compute-resources controller — the same
      # extend-the-core-controller pattern the form partials already ride.
      # The action and its Apipie docs ride class_eval (the `api` DSL needs
      # the method adjacent in the class body); authorization rides a
      # prepended module so core's own action_permission keeps answering for
      # every other action (see the module for why that mapping is
      # load-bearing). before_action :find_resource is deduped by Rails when
      # to_prepare re-runs, same filter same options.
      Api::V2::ComputeResourcesController.prepend Api::V2::ComputeResourcesControllerHyperv
      Api::V2::ComputeResourcesController.class_eval do
        # Named door, not find_resource itself — registering the same filter
        # name twice with different options REPLACES core's callback and
        # nil-ops every other action (the module documents the measured 500).
        before_action :find_resource_for_switch_hosts, only: [:switch_hosts]

        api :GET, '/compute_resources/:id/switch_hosts',
            N_('List the virtual-switch names each node of a Hyper-V compute resource answers')
        param :id, :number, desc: N_('ID of a compute resource')
        param :cluster_name, String, desc: N_('Optional name of the cluster whose nodes to map. ' \
                                              'A stand-alone resource, and a clustered one asked without this, answer their endpoint alone.'),
              allow_blank: true
        def switch_hosts
          # The route sits on core's controller, so every compute resource
          # core lists can be asked — but the answers live on this provider
          # alone. A VMware resource asked for switch hosts is a wrong
          # request, not a crash: the bare switch_hosts_map used to answer it
          # with a NoMethodError 500.
          unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
            render_error format(_('%s is not a Hyper-V compute resource.'), name: @compute_resource.name),
                          status: :unprocessable_entity
            return
          end

          @switch_hosts = @compute_resource.switch_hosts_map(params[:cluster_name].presence)
          @endpoint_switches = @compute_resource.endpoint_switch_list
          # layout: false — this payload is one object's map, not a
          # collection; core's index layout belongs to the paginated actions.
          render :switch_hosts, layout: false
        end
      end
    end
    #
    # initializer 'foreman_hyperv.register_gettext', after: :load_config_initializers do
    #   locale_dir = File.join(File.expand_path('../..', __dir__), 'locale')
    #   locale_domain = 'foreman_hyperv'
    #   Foreman::Gettext::Support.add_text_domain locale_domain, locale_dir
    # end
  end
end
