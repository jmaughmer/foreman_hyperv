# frozen_string_literal: true

# hygiene: size-exempt

require 'fog/hyperv/utils/ps_quote'
require 'ipaddr'
require 'zlib'

module ForemanHyperv
  # The compute-resource verb surface that binds fog calls to Foreman's
  # contract.
  # rubocop:disable-next Metrics/ClassLength
  class Hyperv < ::ComputeResource
    include ComputeResourceCaching
    include ForemanHyperv::SafeDestroy
    include ForemanHyperv::NodeAddressing
    include ForemanHyperv::ClusterRoles
    include ForemanHyperv::ClusterRegistration
    include ForemanHyperv::ClusterPlacement
    include ForemanHyperv::TransportSettings
    include ForemanHyperv::BootdiskProvisioning
    include ForemanHyperv::BootdiskEject
    include ForemanHyperv::ClusterInventory
    include ForemanHyperv::VmAssociation
    include ForemanHyperv::SwitchListing
    include ForemanHyperv::EndpointIdentity
    include ForemanHyperv::VMFinder

    before_validation :reconcile_key_pass_clear

    validates :url, :user, :password, presence: true
    validate :hyperv_node_overrides_shape
    validate :hyperv_ca_trust_path_shape
    validate :hyperv_transport_choice
    validate :hyperv_transport_identities
    validate :hyperv_wire_waits
    validate :hyperv_cache_ttl
    after_validation :validate_connectivity unless Rails.env.test?

    # Request-scoped, not persisted: computers whose registration read failed.
    attr_accessor :unreachable_cluster_computers
    # Speculative endpoint-side reads started for this instance's first listing.
    attr_reader :listing_pipeline

    FAILBACK_NO_ROLE_REFUSAL =
      N_('Automatic failback was asked for a machine that will not carry a ' \
         'cluster role: failback is a property of the role, so there is nothing ' \
         'to set it on. Choose a cluster (and keep the machine clustered), or ' \
         'uncheck failback. Nothing was asked of the host and nothing was ' \
         'created.')

    # Static-MAC candidates tried per adapter, spread across the host's range.
    MAC_ASSIGN_ATTEMPTS = 16

    # Placeable datastores offered to the form/API; empty list for stand-alone.
    ApiStorageDomain = Struct.new(:name, :id, :capacity, :freespace, :uncommitted)

    DESTROY_INDETERMINATE_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the cluster classification reads did not answer on this ' \
         'attempt, and an unreadable endpoint is not a license to delete. ' \
         'Nothing was stopped and nothing was deleted; the reads are made ' \
         'again on the next attempt.')
    DESTROY_ROLE_UNKNOWN_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the machine\'s cluster role did not answer, and a role that ' \
         'cannot be checked cannot be safely left behind. Nothing was stopped ' \
         'and nothing was deleted; the reads are made again on the next attempt.')

    DESTROY_CHECKPOINTED_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the machine has checkpoints, and deleting its disks would ' \
         'orphan the differencing disks that name them. Merge or remove the ' \
         'checkpoints first. Nothing was stopped, detached or deleted.')
    DESTROY_CHECKPOINT_UNKNOWN_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the checkpoint read did not answer, and a chain that ' \
         'cannot be seen cannot be proven absent. Nothing was stopped, ' \
         'detached or deleted; the read is made again on the next attempt.')

    DISK_UNATTRIBUTED_REFUSAL =
      N_('Removing that disk is refused: its file is not attributable to this ' \
         'machine’s folder or a storage root the hypervisor named, or its ' \
         'sharing state is not proven absent, and deleting a disk another ' \
         'machine may be reading destroys the wrong thing. Nothing was ' \
         'detached and no file was deleted; the disk stays exactly as it is.')

    # One pause shared by the role index, cluster gate and cluster listing.
    FLAP_RETRY_DELAY_SECONDS = 2
    # Value carried on both ends of a failback window when none is set.
    FAILBACK_WINDOW_DISABLED = 4_294_967_295

    def self.provider_friendly_name
      'Hyper-V'
    end

    def self.available?
      Fog::Compute.providers.include?(:hyperv)
    end

    def self.model_name
      ComputeResource.model_name
    end

    def supports_update?
      true
    end

    def editable_network_interfaces?
      true
    end

    def capabilities
      %i[build bootdisk]
    end

    def test_connection(options = {})
      validate_connectivity(options)
    end

    def validate_connectivity(options = {})
      return unless connection_properties_valid?
      return false if errors.any?

      error = connection_error(fresh: options[:force] || new_record? || changed?)
      errors.add(:base, error) if error
    end

    # Get-VMHost proves the account can manage Hyper-V, unlike fog's valid?.
    # An explicit or edited test reads live; form renders ride the
    # fingerprinted cache.
    #
    # @return [String, nil] the reason the connection can not be used
    def connection_error(fresh: false)
      attributes = fresh ? live_hypervisor_attributes : hypervisor_attributes
      cache.write(hypervisor_cache_key, attributes) if fresh && attributes && cache.cache_enabled?
      attributes ? nil : format(_('%<url>s did not return a Hyper-V host'), url: url)
    rescue StandardError => e
      e.message
    end

    def connection_valid?
      return false if url.blank? || user.blank? || password.blank?

      connection_error.nil?
    end

    def connection_properties_valid?
      errors[:url].empty? && errors[:user].empty? && errors[:password].empty?
    end

    def caching_enabled
      true
    end

    def provided_attributes
      super.merge(mac: :mac)
    end

    # Hyper-V has no zones; the honest answer is an empty list, not a 500.
    def available_zones
      []
    end

    def new_vm(attr = {})
      # Validate and gate the input before it reaches fog's mass-assign.
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      # Work on our own copy: the caller's hash is never mutated, and string
      # keys become the symbols fog's mass-assign expects.
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      validate_placement!(attr)
      apply_firmware_attributes(attr)
      attr.delete :id

      vm = super
      # Core's new_vm returns nil when the connection test failed (and callers
      # like pretty_vm_attrs tolerate that).
      return nil if vm.nil?

      iface_nested_attrs = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      vm.network_adapters = iface_nested_attrs.map do |iface|
        iface.delete :id
        # The form nests the provider's own keys under compute_attributes —
        # the validators read the same shape; the top level carries
        # Foreman's NIC keys.
        compute = iface[:compute_attributes] || iface
        Fog::Hyperv::Compute::NetworkAdapter.new(service: vm.service, vm: vm).tap do |nic|
          compute.select { |_, v| v.present? }.each do |k, v|
            # Foreman's own NIC keys ride the same payload; fog's adapter
            # answers the keys it declares, and nothing else is this
            # object's to set.
            next unless nic.respond_to?(:"#{k}=")

            nic.send(:"#{k}=", v)
          end
        end
      end
      volume_nested_attrs = nested_attributes_for :volumes, attr[:volumes_attributes]
      vm.hard_drives = volume_nested_attrs.map do |volume_attr|
        volume_attr.delete :id
        Fog::Hyperv::Compute::HardDrive.new(service: vm.service, vm: vm).tap do |hdd|
          volume_attr.select { |_, v| v.present? }.each do |k, v|
            next unless hdd.respond_to?(:"#{k}=")

            hdd.send(:"#{k}=", v)
          end
        end
      end
      vm
    end

    # Assembled here and nowhere else: every key fog is handed arrives through this one contract.
    # rubocop:disable-next Metrics/MethodLength
    def create_vm(attr = {})
      # The VHDs this call creates, so the rollback can delete exactly its own
      # files: New-VHD creates a new file or fails — it never adopts.
      created_vhds = []
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)

      attr = vm_instance_defaults.merge(attr)
      attr.delete :computer_name if attr[:computer_name].blank?
      start = Foreman::Cast.to_bool(attr.delete(:start))
      # A bootdisk machine must not boot during its own build.
      start = false if attr[:provision_method].to_s == 'bootdisk'

      apply_firmware_attributes(attr)

      validate_vm(attr, new: true)
      validate_interfaces(attr)
      validate_volumes(attr)

      auto_failback = Foreman::Cast.to_bool(attr[:auto_failback])
      if auto_failback && (attr[:cluster_name].blank? || !clusterize?(attr))
        raise ForemanHyperv::OperationRefused, FAILBACK_NO_ROLE_REFUSAL
      end

      validate_placement!(attr)

      cluster = cluster_named(attr[:cluster_name])
      storage = placement_storage(cluster, attr)

      # A chosen storage with no mount path refuses the create outright.
      if storage && storage.id.to_s.strip.empty?
        raise ForemanHyperv::OperationRefused.new(STORAGE_BLANK_PATH_REFUSAL, volume: sanitize_text(storage.name))
      end

      # Identity ladder: self rung serves through this client; a named node
      # reaches its per-node client via operator override or cluster discovery.
      build_client = client
      computer = attr[:computer_name].presence
      routed_via_node = false
      if computer && !self_rung_name?(computer)
        override = node_override(computer)
        computer = override.split(':', 2).first if override
        computer = discover_node_address(computer) if override.nil?
        build_client = client_for_node(attr[:computer_name])
        routed_via_node = true
      end

      # The placement folder is the placed volume's mount plus a machine folder.
      placement_path = [storage.id, attr[:name]].join('\\') if storage

      vm = build_client.servers.new(
        name: attr[:name],
        computer_name: computer || hypervisor.name,
        placement_path: placement_path,
        generation: attr[:generation],
        dynamic_memory_enabled: Foreman::Cast.to_bool(attr[:dynamic_memory_enabled]),
        memory_startup: attr[:memory_startup].to_i,
        memory_minimum: attr[:memory_minimum].to_i,
        memory_maximum: attr[:memory_maximum].to_i,
        processor_count: attr[:processor_count].to_i,
        notes: attr[:notes]
      )
      # A self-rung machine must carry the name the endpoint gives itself.
      raise ForemanHyperv::OperationRefused.new(SELF_RUNG_REFUSAL, SELF_RUNG_CREATE) \
        unless routed_via_node || self_rung?(vm)

      # The config root is named by the machine's own host.
      config_root = if storage
                      storage.id
                    elsif routed_via_node
                      routed_config_root(build_client, attr[:computer_name])
                    else
                      hypervisor.virtual_machine_path
                    end

      vm.create(
        # TODO: should be :VHD if image build - when image build support exists
        boot_device: attr[:boot_device].present? ? attr[:boot_device].to_sym : :NetworkAdapter,
        path: config_root
      )
      # The host's create answer erases placement; re-assert it before disks build.
      vm.placement_path = placement_path if placement_path

      if vm.generation == :UEFI
        vm.secure_boot_enabled = attr[:secure_boot_enabled]
        if Foreman::Cast.to_bool(attr[:tpm_enabled])
          security = vm.security
          security.change_key_protector :new
          security.tpm_enabled = true
          security.save
        end
      end

      create_interfaces(vm, attr)
      create_volumes(vm, attr, created_vhds)

      # The role goes on last, once storage is where every node can reach it.
      if cluster && clusterize?(attr)
        # Success is proven by reading the role back, not by the Add's exception.
        # The Add runs on the client the machine was built on, at its resolved identity.
        role_target = routed_via_node ? computer : vm.computer_name
        role_added = add_cluster_role_proven(vm, service: build_client, target: role_target)

        # Failback rides the same client and identity; an unproven add skips here.
        if auto_failback
          build_client.set_cluster_virtual_machine_role_auto_failback(
            id: vm.id, auto_failback: true, computer_name: role_target
          )
        end
      end

      # Hand the held machine the endpoint's switch-name translation, read lazily.
      vm.switch_name_resolver = lambda do |guid|
        next if guid.blank?

        switches(nil).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }&.name
      end

      vm.start if start
      vm
    rescue StrandIndeterminate
      # Neither success nor failure is established: no teardown, leave all untouched.
      logger.warn 'Cluster role add ended indeterminate: the virtual machine, its disks and any role ' \
                  "at #{sanitize_text(vm&.path)} were left untouched"
      raise
    rescue StandardError
      if vm&.persisted?
        # Rollback detaches disks rather than deleting them; the folder delete
        # is decided only when no disk file still lives inside it.
        remove_cluster_role(vm) if role_added
        begin
          vm.stop(turn_off: true) if vm.state != :Off
        rescue StandardError => e
          # A stop that cannot run (or raises) must never mask the original
          # create error or skip the teardown below: the machine stays, the
          # disks and folder ride on.
          logger.warn "Rollback could not stop #{sanitize_text(vm.name)}: #{e.message}"
        end
        vm.hard_drives.each { |hdd| hdd.destroy(underlying: false) }
        # Only the VHDs this call created are deleted; any pre-existing disk
        # stays detach-only. A failed delete warns with the path and leaves
        # the teardown running — and its file stays OUT of the folder
        # verdict's exclusion list, because it still lives.
        deleted = created_vhds.filter_map { |vhd| vhd.path if destroy_created_vhd(vhd) }
        begin
          vm.destroy(underlying: rollback_folder_delete?(vm, exclude_paths: deleted))
        rescue Fog::Hyperv::Errors::UnsafeDeletion => e
          logger.warn "Keeping config folder of #{vm.name}: #{e.message}"
          vm.destroy(underlying: false)
        end
      end

      raise
    end

    def save_vm(uuid, web_attr)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      attr = web_attr.deep_symbolize_keys
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      # Placement strings the submission names must be hypervisor members.
      validate_placement!(attr)
      attr.delete :start

      # Completeness is decided on the merged whole; writes only for named keys.
      vm = find_vm_for_change(uuid)
      merged = vm.attributes.merge(attr)

      validate_vm(merged)
      validate_interfaces(merged)
      validate_volumes(merged)

      vm.processor_count = merged[:processor_count].to_i if attr.key?(:processor_count)
      vm.notes = merged[:notes].presence if attr.key?(:notes)
      vm.memory_startup = merged[:memory_startup].to_i if attr.key?(:memory_startup)
      if attr.key?(:dynamic_memory_enabled)
        vm.dynamic_memory_enabled = Foreman::Cast.to_bool(merged[:dynamic_memory_enabled])
      end
      # min/max are dynamic memory's own settings: an edit naming them IS a
      # dynamic-memory edit even when it does not repeat the flag, and the
      # machine's current answer decides whether they mean anything at all.
      if vm.dynamic_memory_enabled
        flag_named = attr.key?(:dynamic_memory_enabled)
        vm.memory_minimum = merged[:memory_minimum].to_i if flag_named || attr.key?(:memory_minimum)
        vm.memory_maximum = merged[:memory_maximum].to_i if flag_named || attr.key?(:memory_maximum)
      end
      # false.present? is false in ActiveSupport — gating on presence would
      # silently skip the disable the caller explicitly asked for.
      if vm.generation == :UEFI && attr.key?(:tpm_enabled) && !attr[:tpm_enabled].nil? && attr[:tpm_enabled] != ''
        security = vm.security
        security.tpm_enabled = Foreman::Cast.to_bool(merged[:tpm_enabled])
        security.change_key_protector :new if security.tpm_enabled && security.key_protector.nil?
        security.save
      end
      if merged[:foreman_firmware].present? && attr.key?(:foreman_firmware)
        # The generation of an existing VM can not be changed, only its secure boot setting
        apply_firmware_attributes(merged, set_generation: false)
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      elsif attr.key?(:secure_boot_enabled)
        # A raw-API edit naming Secure Boot without the firmware selector writes
        # the flag directly; the machine's generation still has the last word.
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      end

      update_interfaces(vm, merged) if attr.key?(:interfaces_attributes)
      update_volumes(vm, merged) if attr.key?(:volumes_attributes)
      vm.save if vm.dirty?
      # Preferred owners applied after the save, so a refusal never half-writes.
      apply_preferred_owners(vm, attr[:preferred_owners]) if attr.key?(:preferred_owners)
      vm
    end

    # One contract: NotFound, route invalidation and bootdisk cleanup run in exactly this order.
    # rubocop:disable-next Metrics/MethodLength
    def destroy_vm(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      vm = find_vm_for_change(uuid)
      return true if vm.nil?

      # Clustered machines are destroyable: un-cluster, then delete. Every
      # decision is made before anything is mutated.
      state = standalone_destroy_state(vm)
      raise ForemanHyperv::OperationRefused, DESTROY_INDETERMINATE_REFUSAL if state == :indeterminate
      # A stand-alone endpoint wearing another machine's name is per-node addressing.
      raise ForemanHyperv::OperationRefused.new(SELF_RUNG_REFUSAL, SELF_RUNG_DESTROY) if state == :not_self

      role_answer =
        if state == :clustered
          answer = vm.is_clustered
          raise ForemanHyperv::OperationRefused, DESTROY_ROLE_UNKNOWN_REFUSAL if answer.nil?

          answer
        else
          false
        end

      # Roots and folder attribution are read once and shared with every drive check.
      roots = storage_roots
      machine_folder = folder_deletion_path(vm, roots: roots)
      # The chain question runs while everything is intact.
      case checkpoint_verdict(vm)
      when :absent then nil
      when :present then raise ForemanHyperv::OperationRefused, DESTROY_CHECKPOINTED_REFUSAL
      else raise ForemanHyperv::OperationRefused, DESTROY_CHECKPOINT_UNKNOWN_REFUSAL
      end
      folder_delete = !machine_folder.nil?
      drive_deletes = []
      vm.hard_drives.each do |hdd|
        delete_file = drive_deletion_allowed?(vm, hdd, roots: roots, machine_folder: machine_folder)
        if !delete_file && file_lives_in?(hdd, machine_folder)
          # A kept file inside the folder keeps the folder: the delete recurses.
          logger.warn "The disk file #{hdd.path} of #{vm.name} stays, and its folder with it: " \
                      'a folder delete that recurses over a file this destroy refused is not a verdict'
          folder_delete = false
        end
        drive_deletes << [hdd, delete_file]
      end

      vm.stop(turn_off: true) unless vm.state == :Off
      # The role is released only when the cluster answered one for this machine.
      remove_cluster_role(vm) if role_answer
      delete_vhd_paths = drive_deletes.select { |_h, del| del }.map { |h, _| h.path }.compact
      begin
        vm.teardown(delete_vhd_paths: delete_vhd_paths, underlying: folder_delete)
      rescue Fog::Hyperv::Errors::UnsafeDeletion => e
        # The fog-side attribution read kept the config folder: keep every file.
        logger.warn "Keeping config folder of #{vm.name}: #{e.message}"
        vm.teardown(delete_vhd_paths: delete_vhd_paths, underlying: false)
      end
      # The machine is gone; a route naming the node that held it would only
      # send the next lookup on a doomed dial, and a ride claim for a machine
      # that no longer exists would hold its staged bytes for the whole TTL.
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    end

    def update_required?(old_attrs, new_attrs)
      new_attrs.deep_symbolize_keys[:volumes_attributes]&.each_value do |hdd|
        if hdd[:id].present? && hdd[:_delete] == '1'
          Rails.logger.debug 'Scheduling compute instance update because a volume was removed'
          return true
        elsif hdd[:id].blank? && hdd[:_delete] != '1'
          Rails.logger.debug 'Scheduling compute instance update because a new volume was added'
          return true
        end
      end
      new_attrs.deep_symbolize_keys[:interfaces_attributes]&.each_value do |iface|
        if iface[:id].present? && iface[:_destroy] == '1'
          Rails.logger.debug 'Scheduling compute instance update because an interface was removed'
          return true
        elsif iface[:id].blank? && iface[:_destroy] != '1'
          Rails.logger.debug 'Scheduling compute instance update because a new interface was added'
          return true
        end
      end

      deep_update_required = proc do |path, old, new|
        old.merge(new) do |k, old_v, new_v|
          k_path = path + [k]
          if %i[allowed_vlan_ids secondary_vlan_ids].include?(k)
            old_v = Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list(FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(old_v.to_s))
            new_v = Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list(FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(new_v.to_s))
          end

          if old_v.is_a?(Hash) && new_v.is_a?(Hash)
            deep_update_required.call(k_path, old_v, new_v)
          elsif old_v.to_s != new_v.to_s
            Rails.logger.debug do
              "Scheduling compute instance update because #{k_path.join('.')} " \
                "changed it's value from '#{old_v}' (#{old_v.class}) " \
                "to '#{new_v}' (#{new_v.class})"
            end
            return true
          end
          new_v
        end
      end
      deep_update_required.call([], old_attrs.deep_symbolize_keys, new_attrs.deep_symbolize_keys)

      false
    end

    def new_interface(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :nic)
      Fog::Hyperv::Compute::NetworkAdapter.new attr
    end

    def new_volume(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :hdd)
      # Work on our own copy: the caller's hash is never mutated, and string
      # keys become the symbols the splat below requires.
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      basename = attr.delete(:basename) { 'Disk' }
      size = attr.delete(:size)

      vhd = client.vhds.new({ basename: basename, size: size }.compact)
      Fog::Hyperv::Compute::HardDrive.new vhd: vhd, **attr
    end

    def vm_instance_defaults
      super.merge(
        generation: 2,
        memory_startup: 1024.megabytes,
        processor_count: 1,
        interfaces: [new_interface]
      )
    end

    def vm_compute_attributes(vm)
      attr = super.slice(
        :computer_name, :name, :generation,
        :dynamic_memory_enabled,
        :memory_maximum, :memory_minimum, :memory_startup,
        :notes, :processor_count,
        # The rows core's change-detect compares against the submission:
        # without them a VLAN switch or a resize never schedules the update
        # that writes it, because there is nothing on the old side to
        # compare against.
        :volumes_attributes, :interfaces_attributes
      )
      attr[:foreman_firmware] = vm.foreman_firmware_type
      attr[:tpm_enabled] = vm.tpm_enabled
      # The current preferred-owners list, when it can be honestly offered.
      owners = cluster_preferred_owners_for(vm)
      attr[:preferred_owners] = owners if owners

      attr
    end

    def set_vm_volumes_attributes(vm, vm_attrs)
      volumes = vm.hard_drives || []
      vm_attrs[:volumes_attributes] = volumes.each_with_index.to_h do |volume, index|
        [index.to_s, volume.compute_attributes]
      end
      vm_attrs
    end

    def set_vm_interfaces_attributes(vm, vm_attrs)
      interfaces = vm.interfaces || []
      vm_attrs[:interfaces_attributes] = interfaces.each_with_index.to_h do |interface, index|
        # Nested — the shape the form submits: the provider's keys ride
        # under compute_attributes, where change-detect compares them
        # against the submission's own nested block. The MAC is structural
        # — the compute form never edits it — so it stays out of the row.
        [index.to_s, { compute_attributes: interface.compute_attributes }]
      end
      vm_attrs
    end

    # On a cluster the instance list is the cluster's inventory: Get-VM answers
    # only for the node it ran on, so the listing gets the same per-owner reach
    # actions use, with speculative reads overlapped on their own clients.
    def vms(attrs = {})
      launch_listing_pipeline unless instance_variable_defined?(:@listing_pipeline) || cached_cluster_verdict == false

      return client.servers(attrs) unless cluster_endpoint?

      ClusterNodeServers.new(self, pipeline: @listing_pipeline)
    end

    protected

    # Start the speculative endpoint-side reads once per resource instance.
    # The verdict the page already holds decides what starts: a known cluster
    # starts the reads at t=0, a cold start chains them behind the probe's
    # CLUSTER answer, and the role listing rides the same gate on its own
    # fresh client.
    def launch_listing_pipeline
      @listing_pipeline = ListingPipeline.start(self, verdict: cached_cluster_verdict) do |roles_client|
        pipelined_role_read(roles_client)
      end
    end

    # The node the read ran through (vm.computer_name); for a stand-alone
    # machine that is the owner itself.
    def reading_node(vm)
      vm.computer_name
    end

    def validate_vm(attr, new: false)
      raise Foreman::Exception, _('VM lacks generation') if new && attr[:generation].blank?
      raise Foreman::Exception, _('VM lacks memory') unless attr[:memory_startup].to_i.positive?
      raise Foreman::Exception, _('VM lacks CPUs') unless attr[:processor_count].to_i.positive?

      return unless Foreman::Cast.to_bool(attr[:dynamic_memory_enabled])
      raise Foreman::Exception, _('VM lacks memory minimum') unless attr[:memory_minimum].to_i.positive?
      raise Foreman::Exception, _('VM lacks memory maximum') unless attr[:memory_maximum].to_i.positive?
    end

    # Hyper-V has no firmware setting of its own: gen1 is BIOS, gen2 is UEFI.
    # Turn the resolved firmware into the generation and secure-boot settings.
    def apply_firmware_attributes(attr, set_generation: true)
      firmware_type = attr.delete(:firmware_type).to_s
      attr.merge!(process_firmware_attributes(attr[:foreman_firmware], firmware_type, attr[:provision_method]))

      # A boot disk follows its firmware: an explicit UEFI (or Secure Boot)
      # choice rides Gen 2 with the security settings the firmware merge just
      # composed; Automatic, blank, or BIOS is a Gen 1 machine. The generation
      # override rides the merge so it beats vm_instance_defaults' generation.
      if set_generation && attr[:provision_method].to_s == 'bootdisk'
        attr[:generation] = attr[:foreman_firmware].to_s.include?('efi') ? 2 : 1
        return attr
      end

      # The generation is only set when a firmware was actually chosen, hosts that
      # carry no firmware at all keep the default generation.
      return attr if !set_generation || attr[:foreman_firmware].blank?

      firmware = resolve_automatic_firmware(attr[:firmware], firmware_type)
      attr[:generation] = firmware == 'bios' ? 1 : 2
      attr
    end

    def generate_secure_boot_settings(firmware)
      return {} unless firmware.to_s.include?('efi')

      {
        secure_boot_enabled: firmware.to_s.end_with?('secure_boot')
      }
    end

    def validate_interfaces(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' }
      interfaces.each do |iface|
        compute = iface[:compute_attributes] || iface
        validate_interface_legacy_shape(compute, attr[:generation])
        validate_interface_vlan(compute)
      end
    end

    def validate_interface_legacy_shape(compute, generation)
      return unless explicit_legacy(compute) && %w[2 UEFI].include?(generation.to_s)

      raise Foreman::Exception, _('A generation 2 virtual machine cannot carry a legacy network adapter')
    end

    def validate_interface_vlan(compute)
      # A NIC that never spoke VLAN carries no VLAN intent: nothing to verify.
      case compute[:vlan_operation_mode].to_s
      when '', 'Untagged' then nil
      when 'Access'
        raise Foreman::Exception, _('Interface is missing access VLAN') unless compute[:access_vlan_id].to_i.positive?
      when 'Trunk'
        raise Foreman::Exception, _('Interface is missing native VLAN') unless compute[:native_vlan_id].to_i.positive?
        raise Foreman::Exception, _('Interface is missing allowed VLANs') if compute[:allowed_vlan_ids].blank?
      when 'Private'
        validate_private_vlan(compute)
      else
        raise Foreman::Exception, _('Interface has unknown VLAN mode')
      end
    end

    def validate_private_vlan(compute)
      raise Foreman::Exception, _('Interface is missing primary VLAN') unless compute[:primary_vlan_id].to_i.positive?

      if compute[:vlan_private_mode].to_s == 'Promiscuous'
        raise Foreman::Exception, _('Interface is missing secondary VLANs') if compute[:secondary_vlan_ids].blank?
      elsif !compute[:secondary_vlan_id].to_i.positive?
        raise Foreman::Exception, _('Interface is missing secondary VLAN')
      end
    end

    # A switch GUID names one node's switch; translate back to the shared name
    # so fog dials Get-VMSwitch -Name on the node the machine lives on.
    def resolve_nic_switch(iface)
      iface ||= {}
      guid = iface[:switch_id].presence
      return iface unless guid

      shared = switches(nil).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }
      return iface unless shared

      iface.merge(switch_name: shared.name).except(:switch_id)
    end

    def create_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      # Rows the UI marked for removal before the machine existed never join it.
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      logger.debug "Creating interfaces with: #{interfaces}"
      media_boot = attr[:provision_method].to_s == 'bootdisk'
      first_provisioned = false
      interfaces.each do |iface|
        # The VM is pre-created with one NIC regardless of given creation options, so configure that one first
        nic = first_provisioned ? nil : vm.network_adapters.first
        first_provisioned = true
        configure_created_nic(nic || vm.network_adapters.new, iface, media_boot)
      end
      # ONE full-field read for the gate, the taken set and the walk: a
      # projected read carries no id, and the models must stay writable.
      adapters = vm.network_adapters.all
      assign_static_macs(vm, adapters) if adapters.any?(&:dynamic_mac_address_enabled)
    end

    def configure_created_nic(nic, iface, media_boot)
      apply_nic_writes(nic, resolve_nic_switch(iface.except(:identity, :ip, :ip6, :is_legacy)))
      apply_create_legacy_shape(nic, iface, media_boot)
      nic.save
    end

    def update_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      logger.debug "Updating interfaces with: #{interfaces}"
      machine_off = vm.state == :Off
      # One read for every identity the edit carries, instead of one per NIC;
      # an edit with only brand-new NICs pays no adapter read at all.
      adapters_by_id =
        if interfaces.any? { |interface| (interface[:compute_attributes] || interface)[:identity].present? }
          vm.network_adapters.all.index_by { |nic| nic.id.to_s.downcase }
        else
          {}
        end
      interfaces.each { |interface| save_updated_interface(vm, interface, machine_off, adapters_by_id) }
    end

    def save_updated_interface(vm, interface, machine_off, adapters_by_id = {})
      # The flat API payload carries the NIC keys at the top level; the form
      # nests the provider's under compute_attributes. Both are the intent.
      compute = resolve_nic_switch(interface[:compute_attributes] || interface)
      legacy_asked = explicit_legacy(compute)
      attrs = compute.except(:is_legacy)
      if attrs[:identity].present?
        # The listing is the fast path; the per-NIC get stays the contract
        # for an identity the listing does not carry.
        nic = adapters_by_id[attrs[:identity].to_s.downcase] || vm.network_adapters.get(attrs[:identity])
        return nic.destroy if interface[:_destroy] == '1'
      else
        return if interface[:_destroy] == '1'
        # An existing Foreman row without an identity is the sync's to map,
        # not the adapter's to create: an unmapped row must not grow an
        # adapter on every edit.
        return if interface[:id].present?

        nic = vm.network_adapters.new
      end
      apply_nic_writes(nic, attrs)
      apply_update_legacy_shape(nic, legacy_asked, vm, machine_off)
      nic.mac ||= interface[:mac].presence
      nic.save
    end

    # Only an answer that actually carries an intent: a key absent or blank
    # means "the caller never spoke about the shape", not "synthetic".
    def explicit_legacy(iface)
      return nil unless iface.key?(:is_legacy)

      raw = iface[:is_legacy]
      return nil if raw.nil? || raw.to_s.strip.empty?

      Foreman::Cast.to_bool(raw)
    end

    def apply_nic_writes(nic, attrs)
      # attrs arrives resolved (callers run resolve_nic_switch first): the
      # switch identity is a name by the time it gets written.
      attrs.each do |k, v|
        # The form and the API carry Foreman's own NIC keys (identifier,
        # subnet_id, managed, …) beside fog's: only the setters the adapter
        # answers are written — the rest are not this object's to set.
        next unless nic.respond_to?(:"#{k}=")

        nic.send(:"#{k}=", v.is_a?(FalseClass) ? false : v.presence)
      end
    end

    # New-VM's automatic generation 1 NIC is a legacy adapter, and its driver
    # (the tulip family) is gone from enterprise Linux installers: the machine
    # boots its media blind to the network. An explicit intent always wins;
    # otherwise only the boot disk converts the pre-created NIC, because it is
    # the only build whose media must see the network. The fog update composes
    # the compound for a legacy→synthetic change and the answer's identity
    # merges through the model's own save path, so this write lands on live
    # hardware.
    def apply_create_legacy_shape(nic, iface, media_boot)
      legacy_asked = explicit_legacy(iface)
      if !legacy_asked.nil?
        nic.is_legacy = legacy_asked
      elsif nic.persisted? && nic.is_legacy && media_boot
        nic.is_legacy = false
      end
    end

    def apply_update_legacy_shape(nic, legacy_asked, vm, machine_off)
      return if legacy_asked.nil?

      if legacy_asked && nic.persisted? && nic.is_legacy != true
        raise ForemanHyperv::OperationRefused,
              _('Changing an existing synthetic network adapter to a legacy network adapter is not supported')
      end
      if legacy_asked && !nic.persisted? && vm.generation == :UEFI
        raise ForemanHyperv::OperationRefused,
              _('A generation 2 virtual machine cannot carry a legacy network adapter')
      end
      if !legacy_asked && nic.persisted? && nic.is_legacy && !machine_off
        raise ForemanHyperv::OperationRefused,
              _('Converting a legacy network adapter to a synthetic one needs the virtual machine to be off')
      end

      nic.is_legacy = legacy_asked
    end

    # Assign static MACs from the host's administered range; the
    # populate-by-restart cycle answers only the adapters a walk could not pin.
    # The listener does not refuse a duplicated static MAC at write time — it
    # accepts the write and the collision survives as two machines answering
    # one address — so the walk dedupes against this machine's adapters, the
    # MACs the host itself answers for, and the MACs Foreman has answered for
    # the resource.
    def assign_static_macs(vm, adapters)
      bounds = hypervisor_mac_range
      if bounds.nil?
        logger.warn 'The host MAC range did not answer; new adapters take the populate-by-restart path'
        return populate_macs_by_restart(vm)
      end

      min, max = bounds
      span = max - min + 1
      taken = static_mac_taken_set(adapters, vm)
      # A name-derived start spreads machines across the whole range and keeps
      # a retried create re-walking the same ladder.
      start = Zlib.crc32(vm.name.to_s) % span
      failed = walk_unpinned_adapters(adapters, min, span, start, taken)

      return if failed.empty?

      populate_macs_by_restart(vm)
    end

    # This machine's adapters, the host's own inventory, and Foreman's
    # inventory for this resource — the three places a MAC can already be
    # spoken for.
    def static_mac_taken_set(adapters, vm)
      taken = adapters.filter_map { |nic| nic.mac_address.to_s.delete(':').upcase.presence }
      taken |= in_use_macs_on_this_host(vm)
      taken |= assigned_macs_on_this_resource
      taken
    end

    # The MACs the host itself answers for, read once over the machine's own
    # client: machines built outside Foreman stay outside Foreman's inventory,
    # and their MACs are exactly the duplicates the DB dedupe cannot see. A
    # read that fails degrades the walk to this machine plus Foreman's
    # inventory — the walk still runs.
    def in_use_macs_on_this_host(vm)
      raw = vm.service.get_vm_network_adapter(all: true, _return_fields: %i[mac_address])
      rows = raw.is_a?(Array) ? raw : [raw].compact
      rows.filter_map do |row|
        row.is_a?(Hash) ? row[:mac_address].to_s.delete(':').upcase.presence : nil
      end
    rescue StandardError => e
      logger.warn 'The host MAC inventory read failed; the walk dedupes against this machine and ' \
                  "Foreman's inventory: #{e.class}"
      []
    end

    # One walk over the range, shared across the machine's adapters: each
    # dynamic adapter takes the next address the walk offers. A taken address
    # is stepped over WITHOUT spending a wire attempt, so a block of taken MACs
    # cannot exhaust the walk; only real writes count against the cap. The
    # cursor is shared, so no two adapters receive one MAC.
    def walk_unpinned_adapters(adapters, min, span, start, taken)
      cursor = 0
      failed = []
      adapters.each do |nic|
        next unless nic.dynamic_mac_address_enabled

        attempts = 0
        pinned = false
        while cursor < span && !pinned && attempts < MAC_ASSIGN_ATTEMPTS
          candidate = format('%012X', min + ((start + cursor) % span))
          cursor += 1
          next if taken.include?(candidate)

          attempts += 1
          begin
            nic.dynamic_mac_address_enabled = false
            nic.mac_address = candidate
            nic.save
            taken << candidate
            pinned = true
          rescue StandardError => e
            # The host refused this candidate; the walk moves on.
            logger.warn "The Hyper-V listener refused MAC #{candidate} for a new adapter: #{e.class}"
          end
        end
        failed << nic unless pinned
      end
      failed
    end

    # Fallback: run the machine once so the hypervisor populates dynamic MACs, then pin them.
    def populate_macs_by_restart(vm)
      vm.start
      vm.stop turn_off: true

      vm.network_adapters.reload.each do |nic|
        nic.dynamic_mac_address_enabled = false
        nic.save if nic.dirty?
      end
    end

    # The MACs Foreman has already answered for machines of this resource:
    # the inventory it can see, normalized to the walk's colon-less hex.
    # A machine created outside Foreman stays outside this set — the honest
    # limit of the dedupe; the listener's own refusal would catch that one,
    # if it refused.
    def assigned_macs_on_this_resource
      Nic::Managed.joins(:host)
                  .where(hosts: { compute_resource_id: id })
                  .pluck(:mac)
                  .filter_map { |mac| mac.to_s.delete(':').upcase.presence }
    rescue ActiveRecord::StatementInvalid => e
      logger.warn "The MAC inventory read failed; the walk dedupes against this machine alone: #{e.class}"
      []
    end

    # The host's administered MAC range as integers, or nil when it does not answer.
    def hypervisor_mac_range
      host = hypervisor
      min = host.mac_address_minimum.to_s.delete(':').upcase
      max = host.mac_address_maximum.to_s.delete(':').upcase
      return nil unless /\A\h{12}\z/.match?(min) && /\A\h{12}\z/.match?(max)

      bounds = [min.to_i(16), max.to_i(16)]
      bounds if bounds[0] <= bounds[1]
    rescue StandardError => e
      logger.warn "The host MAC range read failed: #{e.class}"
      nil
    end

    def validate_volumes(attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
      volumes.each do |vol|
        raise Foreman::Exception, _('Volume lacks name') if vol[:basename].blank?

        basename = vol[:basename].to_s
        raise Foreman::Exception, _('Volume name should not include a file extension') if basename =~ /\.vhd[sx]?\z/i
        raise Foreman::Exception, _('Volume name is not a plain file name') unless plain_filename?(basename)
        raise Foreman::Exception, _('Volume lacks size') unless vol[:size_bytes].to_i.positive?
      end
      return unless volumes.group_by { |vol| vol[:basename].downcase }.any? { |_k, v| v.many? }

      raise Foreman::Exception, _('Volume names need to be unique')
    end

    # The basename names ONE file inside the machine's own folder, and the
    # delete path refuses what this gate would let compose: no path, wildcard
    # or control characters, no traversal segment, no trailing dot or space
    # Windows would trim off the name it thinks it was given. Dots INSIDE a
    # name are legal — FQDN-named disks are real.
    def plain_filename?(basename)
      basename.match?(%r{\A[^\\/:*?"<>|\x00-\x1f]+\z}) && basename != '.' &&
        basename.exclude?('..') && !basename.match?(/[. ]\z/)
    end

    def create_volumes(vm, attr, created_vhds)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      # Rows the UI marked for removal before the machine existed never join it.
      volumes.reject! { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
      logger.debug "Creating volumes with: #{volumes}"
      volumes.each do |vol|
        # vm.vhds is bound to THIS machine, so fog composes the disk folder from it.
        vhd_attrs = { basename: vol[:basename], size: vol[:size_bytes].to_i }
        storage = volume_storage(attr, vol)
        # The row's own CSV, not the machine folder's: volume 2+ may place
        # on a different shared volume than the first.
        vhd_attrs[:path] = [storage.id, vm.name, "#{vol[:basename]}.vhdx"].join('\\') if storage
        vhd = vm.vhds.create(vhd_attrs)
        created_vhds << vhd
        vm.hard_drives.create vhd: vhd
      end
    end

    # Delete one VHD this call created. A failure warns with the path and
    # answers false, so the caller keeps the file OUT of the folder verdict's
    # exclusion list — the file still lives, and the folder must keep itself.
    def destroy_created_vhd(vhd)
      vhd.destroy
      true
    rescue StandardError => e
      logger.warn "Rollback could not delete the VHD #{sanitize_text(vhd.path)}: #{e.message}"
      false
    end

    def update_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      logger.debug "Updating volumes with: #{volumes}"
      # One drive listing, one root read, one folder verdict shared below.
      drives_by_id = vm.hard_drives.index_by(&:id)
      roots = storage_roots
      machine_folder = folder_deletion_path(vm, roots: roots)
      # Every requested removal is decided before any is executed.
      deletions = requested_deletions(volumes, drives_by_id, vm, roots: roots,
                                                                 machine_folder: machine_folder)
      deletions.each { |hd| hd.destroy(underlying: true) }

      kept = volumes.select { |volume| volume[:id].present? && volume[:_delete] != '1' }
      current_sizes = batch_vhd_sizes(vm, kept.filter_map { |volume| drives_by_id[volume[:id]]&.path })
      volumes.each do |volume|
        if volume[:id].present?
          next if volume[:_delete] == '1'

          grow_volume(drives_by_id[volume[:id]], volume, current_sizes)
        elsif volume[:_delete] != '1'
          add_new_volume(vm, attr, volume)
        end
      end
    end

    # A row whose drive the machine does not carry is already satisfied:
    # there is nothing to attribute and nothing to destroy — nil.path used to
    # crash the walk instead.
    def requested_deletions(volumes, drives_by_id, vm, roots:, machine_folder:)
      volumes.filter_map do |volume|
        next unless volume[:id].present? && volume[:_delete] == '1'

        hd = drives_by_id[volume[:id]]
        if hd.nil?
          logger.info "Volume row #{sanitize_text(volume[:id])} is not on the machine; nothing to remove"
          next
        end
        unless drive_deletion_allowed?(vm, hd, roots: roots, machine_folder: machine_folder)
          raise ForemanHyperv::OperationRefused, DISK_UNATTRIBUTED_REFUSAL
        end

        hd
      end
    end

    # Hyper-V grows a disk but never shrinks it, so only a real grow asks the
    # wire. A row naming a drive the machine does not carry refuses clearly:
    # resizing it is a lie the wire would answer with a crash, not a no-op.
    def grow_volume(drive, volume, current_sizes)
      if drive.nil?
        raise ForemanHyperv::OperationRefused.new(
          _('Volume %<volume>s is not on the machine: a drive the endpoint does not ' \
            'carry cannot be resized or updated'),
          volume: sanitize_text(volume[:id])
        )
      end

      new_size = volume[:size_bytes].to_i
      return unless new_size.positive?

      if current_sizes.nil?
        # The whole batch read failed: the per-disk lazy read is the fallback.
        current_size = drive.vhd&.size
      else
        current_size = current_sizes[drive.path.to_s.downcase]
        if current_size.nil?
          # The batch ran but this disk's header was unreadable: growing a
          # disk whose header cannot be read would fail anyway.
          logger.warn "Skipping the grow of #{sanitize_text(drive.path)}: " \
                      'the batch VHD size read could not read its header'
          return
        end
      end
      return unless current_size && new_size > current_size

      vhd = drive.vhd
      vhd.size = new_size
      vhd.save
    end

    # An existing machine carries no placement folder: without the row's own
    # CSV the disk would land on node-local default storage.
    def add_new_volume(vm, attr, volume)
      vhd_attrs = { basename: volume[:basename], size: volume[:size_bytes].to_i }
      storage = volume_storage(attr, volume)
      vhd_attrs[:path] = [storage.id, vm.name, "#{volume[:basename]}.vhdx"].join('\\') if storage
      vhd = vm.vhds.create(vhd_attrs)
      begin
        vm.hard_drives.create path: vhd.path
      rescue StandardError
        # The file exists and the drive row never did: leaving it here
        # orphans it exactly like the create path's rollback cleanup.
        destroy_created_vhd(vhd)
        raise
      end
    end

    private

    # The current VHD sizes as one wire round trip (downcased path => bytes).
    # Each path is read inside its own try/catch: one unreadable header does
    # not end the pipeline and cost the remaining disks their sizes. A read
    # that raises wholesale answers nil — the caller tells that apart from a
    # hash that simply omits the paths the wire could not read.
    def batch_vhd_sizes(vm, paths)
      return {} if paths.blank?

      quoted = paths.map { |path| Fog::Hyperv::Utils::PsQuote.quote(path.to_s) }.join(', ')
      script = "foreach ($p in @(#{quoted})) { try { $v = Get-VHD -Path $p -ErrorAction Stop; " \
               '$v.Path + "|" + $v.Size } catch { } }'
      out = vm.service.run_cmd(script, _skip_json: true)&.stdout.to_s
      out.each_line.filter_map do |line|
        path, size = line.strip.split('|', 2)
        next if path.blank? || size.blank?

        [path.downcase, size.to_i]
      end.to_h
    rescue StandardError => e
      logger.warn "The batch VHD size read failed for #{vm.name}: #{e.class}"
      nil
    end
  end
end
