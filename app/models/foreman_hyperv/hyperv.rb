# frozen_string_literal: true

module ForemanHyperv
  # The compute-resource verb surface that binds fog calls to Foreman's
  # contract.
  class Hyperv < ::ComputeResource
    include ComputeResourceCaching
    include ForemanHyperv::SafeDestroy
    include ForemanHyperv::NodeAddressing
    include ForemanHyperv::ClusterRoles
    include ForemanHyperv::ClusterRegistration
    include ForemanHyperv::ClusterPlacement
    include ForemanHyperv::TransportSettings
    include ForemanHyperv::BootdiskProvisioning
    include ForemanHyperv::BootdiskTickets
    include ForemanHyperv::BootdiskEject
    include ForemanHyperv::ClusterInventory
    include ForemanHyperv::VMAssociation
    include ForemanHyperv::SwitchListing
    include ForemanHyperv::EndpointIdentity
    include ForemanHyperv::VMFinder
    include ForemanHyperv::FirmwareAttributes
    include ForemanHyperv::Listing
    include ForemanHyperv::VMAttributes
    include ForemanHyperv::VMEdits
    include ForemanHyperv::VMInterfaces
    include ForemanHyperv::VMVolumes
    include ForemanHyperv::VMCreation
    include ForemanHyperv::ScvmmSettings
    include ForemanHyperv::ScvmmVMSettings
    include ForemanHyperv::ScvmmFabric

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

      apply_creation_security(vm, attr)

      create_interfaces(vm, attr)
      create_volumes(vm, attr, created_vhds)

      # The role goes on last, once storage is where every node can reach it.
      # Success is proven by reading the role back, not by the Add's exception.
      # The Add runs on the client the machine was built on, at its resolved identity.
      if cluster && clusterize?(attr)
        role_target = routed_via_node ? computer : vm.computer_name
        role_added = add_cluster_role_proven(vm, service: build_client, target: role_target)
        ride_failback_after_role(vm, service: build_client, target: role_target, auto_failback: auto_failback)
      end

      wire_switch_name_resolver(vm)

      vm.start if start
      vm
    rescue StrandIndeterminate
      # Neither success nor failure is established: no teardown, leave all untouched.
      logger.warn 'Cluster role add ended indeterminate: the virtual machine, its disks and any role ' \
                  "at #{sanitize_text(vm&.path)} were left untouched"
      raise
    rescue StandardError
      rollback_failed_create(vm, created_vhds: created_vhds, role_added: role_added)
      raise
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

      # Saved holds its state in a file: the teardown discards it with
      # Remove-VMSavedState — the stop verb is for the live states. Every
      # other state but Off stops hard before the removal.
      vm.stop(turn_off: true) unless %i[Off Saved].include?(vm.state)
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
  end
end
