# frozen_string_literal: true

# hygiene: size-exempt

# fog-hyperv's Utils module autoloads six members and PsQuote is not one of
# them — fog's own consumers require the file by path, and so does this site,
# rather than relying on which of fog's internals happened to load first.
# The required file is idempotent (one module definition).
require 'fog/hyperv/utils/ps_quote'
require 'ipaddr'

module ForemanHyperv
  class Hyperv < ::ComputeResource
    include ComputeResourceCaching
    include ForemanHyperv::SafeDestroy
    include ForemanHyperv::NodeAddressing
    include ForemanHyperv::ClusterRoles
    include ForemanHyperv::ClusterRegistration
    include ForemanHyperv::ClusterPlacement
    include ForemanHyperv::TransportSettings
    include ForemanHyperv::BootdiskProvisioning
    include ForemanHyperv::ClusterInventory
    include ForemanHyperv::SwitchListing
    include ForemanHyperv::EndpointIdentity

    validates :url, :user, :password, presence: true
    validate :hyperv_node_overrides_shape
    validate :hyperv_ca_trust_path_shape
    validate :hyperv_transport_choice
    validate :hyperv_transport_identities
    validate :hyperv_wire_waits
    validate :hyperv_cache_ttl
    after_validation :validate_connectivity unless Rails.env.test?

    delegate :servers, to: :client

    # Request-scoped, NOT persisted: the cluster listing reports the computers
    # whose registration reads it could not complete, and the VM index page
    # turns that list into the warning the operator must not miss — a failed
    # read is not a deleted machine. nil on every path that never asks the
    # cluster (stand-alone, API-only); :unreadable when the cluster's own
    # computer list could not be read and the missing set has no names.
    attr_accessor :unreachable_cluster_computers
    # The speculative endpoint-side reads started for this instance's first
    # listing (one page): nil until then, nil forever when they could not
    # start or the stored verdict already said stand-alone.
    attr_reader :listing_pipeline

    # PLG-30: the two shapes of "you asked for failback where failback cannot
    # land". Automatic failback is a property of a cluster ROLE — a stand-alone
    # machine, or a cluster create that opted out of the role (ha_enabled=0),
    # has no object to set it on — and this plugin refuses the contradiction
    # before the wire rather than silently dropping the checkbox an operator
    # just ticked.
    FAILBACK_NO_ROLE_REFUSAL =
      N_('Automatic failback was asked for a machine that will not carry a ' \
         'cluster role: failback is a property of the role, so there is nothing ' \
         'to set it on. Choose a cluster (and keep the machine clustered), or ' \
         'uncheck failback. Nothing was asked of the host and nothing was ' \
         'created.')

    # The destroy-side self rung: the same N6 refusal the create path answers
    # with, worded for a machine that already exists. Per-node addressing is
    # PLG-5a's; until it lands, a VM on another node stays refused — the
    # pre-registered shipping state.
    DESTROY_SELF_RUNG_REFUSAL =
      N_('Destroying a virtual machine on a computer other than this compute ' \
         'resource’s own endpoint is refused until per-node addressing lands: ' \
         'the name the endpoint gives itself did not match the machine’s ' \
         'computer name. Nothing was stopped and nothing was deleted.')

    # Candidates tried, per adapter, when assigning static MAC addresses from
    # the host's administered range. The walk is spread across the range, not
    # stepped cell by cell: the listener refuses an in-use MAC at write time,
    # and a spread finds a free one in one try outside adversarial occupancy.
    MAC_ASSIGN_ATTEMPTS = 16

    # Core's base #available_storage_domains answers "Not implemented for
    # Hyper-V", which the API returns as a 500 for a question that has an
    # honest answer: a stand-alone Hyper-V host has no datastores, and a
    # clustered one has its Cluster Shared Volumes — what a machine's disks
    # go on. An empty list rather than an exception means the UI says "no
    # datastores" and the API says 200 with [], which is the truth.
    #
    # What is offered is what is PLACEABLE: only fog's measured Online state
    # (2) with a confirmed mount path is offered at all; every other shape is
    # excluded, logged naming the volume and the reason. The fields are core's
    # rabl's (name, id, capacity, freespace, uncommitted) and the id stays the
    # mount path because the form and the deprecated route address by it.
    ApiStorageDomain = Struct.new(:name, :id, :capacity, :freespace, :uncommitted)

    # The enablement era still refuses a destroy whose classification reads did
    # not answer: indeterminate is not a decision enablement can spend. The
    # machine stays exactly as it is, with the reads made again on the next
    # attempt — the same cost the pre-enablement unknown carried, worded for
    # the era where clustered machines ARE destroyable.
    DESTROY_INDETERMINATE_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the cluster classification reads did not answer on this ' \
         'attempt, and an unreadable endpoint is not a license to delete. ' \
         'Nothing was stopped and nothing was deleted; the reads are made ' \
         'again on the next attempt.')
    # PLG-39 (review F1): the machine's OWN role question answered "could not
    # tell" while the endpoint classified as a cluster. The cluster may be
    # holding a role for this machine and its disks right now, and a role left
    # behind a deleted machine is the state remove_cluster_role's own contract
    # calls worse than refusing.
    DESTROY_ROLE_UNKNOWN_REFUSAL =
      N_('Destroying a virtual machine on this Hyper-V compute resource is ' \
         'refused: the machine\'s cluster role did not answer, and a role that ' \
         'cannot be checked cannot be safely left behind. Nothing was stopped ' \
         'and nothing was deleted; the reads are made again on the next attempt.')

    # A checkpoint leaves a differencing disk (.avhdx) naming its parent
    # (.vhdx), and deleting the parent under that chain orphans every child —
    # the same silent wrong-thing fog's wire-time chain guard refuses, caught
    # here BEFORE anything is mutated. Deciding the chain (merge or remove the
    # checkpoints) is the operator's call. An unreadable chain is refused with
    # it: a read that did not answer is not a license to delete.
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

    # The enabled era's disk-removal refusal: the fog is the enablement's
    # partner, but THIS disk's file cannot be proven safe to delete — its
    # path is not attributable to the machine, or its sharing state is not
    # proven absent (fog's own contract refuses a drive whose persistent
    # reservations are true or unread, because deleting a disk another running
    # machine reads destroys that machine's data). The whole edit refuses; no
    # part of it half-completes.
    DISK_UNATTRIBUTED_REFUSAL =
      N_('Removing that disk is refused: its file is not attributable to this ' \
         'machine’s folder or a storage root the hypervisor named, or its ' \
         'sharing state is not proven absent, and deleting a disk another ' \
         'machine may be reading destroys the wrong thing. Nothing was ' \
         'detached and no file was deleted; the disk stays exactly as it is.')

    # The two ATTEMPTS constants above keep their role-index name: they
    # count that index's own asks, not the shared wait.
    # PLG-44 renamed this from ROLE_INDEX_RETRY_DELAY_SECONDS: the same flap
    # the role index waits out is the one the cluster gate re-asks over and
    # the cluster listing retries over (review F12). One flap, one pause.
    FLAP_RETRY_DELAY_SECONDS = 2
    # PLG-31: the value a clustered group carries on BOTH ends of its
    # failback window when no window is set — measured on HV-CL01 (§60,
    # re-grounded §74) and documented by this fog's role model. Named here
    # rather than borrowed from fog so the display reads the wire value
    # even on a fog whose model predates that constant.
    FAILBACK_WINDOW_DISABLED = 4_294_967_295

    def self.provider_friendly_name
      'Hyper-V'
    end

    def to_label
      "#{name} (#{provider_friendly_name})"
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

    def validate_connectivity(_options = {})
      return unless connection_properties_valid?
      return false if errors.any?

      error = connection_error
      errors.add(:base, error) if error
    end

    # Fog's valid? reads a Msvm_ComputerSystem instance, which any authenticated
    # user may query: it reports success for hosts the account can not manage,
    # and before fog-hyperv 0.2.2 (unreleased) it never returned true for a
    # remote host at all. Get-VMHost is the call the rest of the provider needs
    # anyway, so validating with it also proves the account can manage Hyper-V.
    #
    # @return [String, nil] the reason the connection can not be used
    def connection_error
      client.hosts.first ? nil : format(_('%<url>s did not return a Hyper-V host'), url: url)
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

    # Hyper-V has no zones — the word names another provider's layout (core aliases
    # it to EC2 availability zones) — and core's base raises "Not implemented for
    # Hyper-V", which the API serves as a 500 for a question whose honest answer is
    # that there are none. Same reasoning as available_storage_domains above. The
    # other endpoints core leaves unimplemented (folders, resource pools, storage
    # pods, flavors, security groups) are left as they are: nothing on the Hyper-V
    # path asks them, and each deserves its own answer rather than a blanket [].
    def available_zones
      []
    end

    def new_vm(attr = {})
      # Before super: core's new_vm mass-assigns this whole hash onto the fog
      # model, and the fog_extensions cluster_name= setter asks the host during
      # assignment. Nothing of the user's has reached fog by the time these two
      # lines finish, and nothing hostile gets past them.
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      validate_placement!(attr)
      apply_firmware_attributes(attr)
      attr.delete :id

      vm = super
      iface_nested_attrs = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      vm.network_adapters = iface_nested_attrs.map do |attr|
        attr.delete :id
        Fog::Hyperv::Compute::NetworkAdapter.new(service: vm.service, vm: vm).tap do |nic|
          attr.select { |_, v| v.present? }.each do |k, v|
            nic.send(:"#{k}=", v)
          end
        end
      end
      volume_nested_attrs = nested_attributes_for :volumes, attr[:volumes_attributes]
      vm.hard_drives = volume_nested_attrs.map do |attr|
        attr.delete :id
        Fog::Hyperv::Compute::HardDrive.new(service: vm.service, vm: vm).tap do |hdd|
          attr.select { |_, v| v.present? }.each do |k, v|
            hdd.send(:"#{k}=", v)
          end
        end
      end
      vm.id = nil
      vm
    end

    def create_vm(attr = {})
      # The gate's first act survives every later unlock: input validation runs
      # before anything else, so a hostile hash hears about the string, not
      # just about the refusal.
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)

      attr = vm_instance_defaults.merge(attr)
      attr.delete :computer_name if attr[:computer_name].blank?
      start = Foreman::Cast.to_bool(attr.delete(:start))
      # A bootdisk machine must not boot during its own build: a running
      # machine refuses the DVD write, the attach queues at prio 900, and
      # core's setComputePowerUp (prio 1000, queued iff start was asked)
      # boots it once the ISO is mounted.
      start = false if attr[:provision_method].to_s == 'bootdisk'

      apply_firmware_attributes(attr)

      validate_vm(attr, new: true)
      validate_interfaces(attr)
      validate_volumes(attr)

      auto_failback = Foreman::Cast.to_bool(attr[:auto_failback])
      if auto_failback && (attr[:cluster_name].blank? || !clusterize?(attr))
        raise ForemanHyperv::OperationRefused, FAILBACK_NO_ROLE_REFUSAL
      end

      # The placement reads: a string the hypervisor does not report refuses.
      validate_placement!(attr)

      cluster = cluster_named(attr[:cluster_name])
      storage = placement_storage(cluster, attr)

      # PLG-14: a chosen storage that answers no mount path refuses the create
      # outright. The pre-PLG-14 code GUESSED twice here — `storage&.id ||
      # hypervisor.virtual_machine_path` put a clustered machine's config on
      # the node's local disk, and the placement folder join named the disk
      # folder relatively (C:\<name>) — and both guesses put files where
      # the cluster cannot follow them. The stand-alone case (no storage at
      # all) keeps its honest fallback below, untouched — PLG-46 later read
      # that fallback for the endpoint's own machine only: a create routed to
      # a named node now hears its root from that node instead.
      if storage && storage.id.to_s.strip.empty?
        raise ForemanHyperv::OperationRefused, format(STORAGE_BLANK_PATH_REFUSAL, volume: storage.name)
      end

      # The identity ladder (N6), decided before the model is built so the
      # model rides the RIGHT client: the self rung serves through this
      # resource's own client; a named node reaches its SEPARATE per-node
      # client through the operator override (PLG-5a — the operator's own
      # assertion, validated at save) or through the address the cluster
      # itself gives the node (PLG-5b — the (w) MSI read, client-role pick
      # rule), with that identity spliced into the model's computer name
      # (N4). A named node neither overridden nor discoverable is per-node
      # addressing with nothing to dial, and the refusal names it — the same
      # fail-closed the reads use.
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

      # PLG-16: the placement folder rides the model through fog's own
      # declared attribute, named BEFORE the machine is built. FOG-17 made fog
      # the one place that composes a machine's disk folder — an absolute
      # placement folder replaces the node's disk root outright, and every
      # shape that used to answer a relative join is refused there by name,
      # not joined. The value is the placed volume's mount folder plus a
      # folder named for the machine: a clustered machine's VHDXs have to sit
      # where every node can reach them. nil — the stand-alone case — names no
      # placement and leaves fog's host-root default in charge (likewise
      # refused rather than joined when the host answers no root).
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
      # N6 self rung: a machine built through this resource's own client has
      # to carry the name the endpoint gives itself (Get-VMHost), compared
      # case-insensitively — a node-routed machine is the one exception the
      # ladder allows, its identity an assertion the ladder already checked:
      # the operator's (validated at save) or the cluster's own network read
      # (PLG-5b), dialled through the node's own client. servers.new has
      # built a model and sent nothing, so this raise tears nothing down.
      raise ForemanHyperv::OperationRefused, SELF_RUNG_REFUSAL unless routed_via_node || self_rung?(vm)

      # PLG-46: the config root is named by the machine's OWN host. The placed
      # volume answers for a create placed on the cluster; a routed create with
      # no volume answers through the routed node's own client, whose read is
      # the machine's host's answer; the endpoint's hypervisor read answers the
      # self rung, exactly as PLG-14 left it. What never answers is the
      # endpoint's read for a machine routed to another machine — the pre-PLG-46
      # `storage&.id || hypervisor.virtual_machine_path` fallthrough — because
      # that root may be the endpoint's local disk and the files named on it
      # land off the node that runs the machine. servers.new has built a model
      # and sent nothing, so the routed read's refusal tears nothing down.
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
      # The host's New-VM answer merges back over the model with every
      # return field — and placement is not something a host knows: it
      # answers the placement an EMPTY STRING, which erases the one named at
      # construction (measured: at disk-build time the live model answered
      # placement "" and the disk took the host's own disk root — empty is
      # fog's own "no placement", so the refused join never saw the folder).
      # The placement is therefore re-asserted, unconditionally, through
      # fog's declared writer while the machine's disks are still to be
      # built; vm.vhds is bound to this exact model, so fog's refused join
      # (FOG-17) composes the disk folder from it.
      vm.placement_path = placement_path if placement_path

      if vm.generation == :UEFI
        vm.secure_boot_enabled = attr[:secure_boot_enabled]
        if attr[:tpm_enabled] == '1'
          security = vm.security
          security.change_key_protector :new
          security.tpm_enabled = true
          security.save
        end
      end

      create_interfaces(vm, attr)
      create_volumes(vm, attr)

      # The role goes on last, once the machine and its disks are where every node
      # can reach them — Add-ClusterVirtualMachineRole will not take a machine whose
      # storage is on a local path. It runs while the machine is off, which it still
      # is at this point, and before the start below.
      #
      # A machine placed into a cluster is clustered by default: on shared storage
      # with no role it fails over as nothing at all, and leaving that out should be
      # the explicit choice (an HA checkbox per VM is the plan for the form; until
      # it exists, ha_enabled answers "no" and nothing else does).
      if cluster && clusterize?(attr)
        # PLG-21a: the Add's own exception proves nothing once it has been sent,
        # so success is proven here by reading the role back, and anything short
        # of finding it raises StrandIndeterminate — which the rescue below
        # answers by touching nothing. role_added stays false until the readback
        # has actually found the role.
        #
        # PLG-27: the Add runs on the client the machine was BUILT on, at the
        # identity the ladder resolved for it. vm.computer_name is not safe on
        # a node-routed machine: the host's create answer merges back over the
        # model, and its ComputerName field is the node's own name (measured:
        # "HV-NODE2"). Fog's host set registers each client's endpoint and the
        # names discovered FOR THAT ENDPOINT — so the owning node's name lives
        # in the per-node client's set and never in the endpoint's, and the
        # endpoint client refused the Add before the cmdlet ran. The self rung
        # keeps the model's name verbatim: the check above proved it is the
        # name the endpoint gives itself, and fog registers that for it.
        role_target = routed_via_node ? computer : vm.computer_name
        role_added = add_cluster_role_proven(vm, service: build_client, target: role_target)

        # PLG-30: the failback the form asked for rides the client the machine
        # was built on at the identity the ladder resolved — the same routing
        # rule the Add above obeys, because this is the same class of cluster
        # write against the same owner. It runs only after the add has been
        # PROVEN (an unproven add strands above and never reaches here), and a
        # cluster that refuses the setting raises through the rollback below:
        # the role this strand provably added comes off and the machine goes
        # with it, rather than half-shipping a machine ordered with a HA
        # setting it does not have. fog's request answers true only when its
        # own read-back proved the write; anything else is an exception.
        if auto_failback
          build_client.set_cluster_virtual_machine_role_auto_failback(
            id: vm.id, auto_failback: true, computer_name: role_target
          )
        end
      end

      # PLG-28: hand the machine core holds (setComputeDetails reads THIS object
      # back to assign MACs) the endpoint's switch-name translation. The NIC
      # records carry the endpoint's GUID for the switch the form offered; the
      # queried adapter of a node-routed machine answers the node's own GUID for
      # the same switch, and only the endpoint's listing proves the two are one
      # name. The lambda reads that listing lazily (it is cached) and answers
      # only what the endpoint itself reports — an unknown GUID stays unresolved.
      vm.switch_name_resolver = lambda do |guid|
        next if guid.blank?

        switches(nil).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }&.name
      end

      vm.start if start
      vm
    rescue StrandIndeterminate
      # Neither success nor failure is established: the machine may already be a
      # cluster-owned role (stop and disk deletes then fight the cluster over
      # the files — TEST-RESULTS finding 22) or may never have reached it. Every
      # teardown would be a guess, so there is none. The strand record went out
      # with the exception's own raise.
      logger.warn 'Cluster role add ended indeterminate: the virtual machine, its disks and any role ' \
                  "at #{sanitize_text(vm&.path)} were left untouched"
      raise
    rescue StandardError
      if vm&.persisted?
        # The rollback stays what PLG-15b made it for the drives: DETACHED,
        # not deleted — a strand's disk files may include a pre-existing disk
        # the form attached, and no rollback may destroy a file it did not
        # prove this strand created. The machine's own folder is the one piece
        # a post-enablement rollback CAN decide (the two-root rule plus its
        # pre-flight below), and it decides it only with the survivor rule:
        # any disk file still living inside the folder keeps the folder,
        # because the folder delete recurses and a silent attach-disk loss is
        # exactly what the rule exists to stop.
        remove_cluster_role(vm) if role_added
        vm.stop
        vm.hard_drives.each { |hdd| hdd.destroy(underlying: false) }
        begin
          vm.destroy(underlying: rollback_folder_delete?(vm))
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
      # Placement strings the SUBMISSION names (computer_name, cluster_name and
      # per-volume datastore) must still be members of what the hypervisor
      # reports — structural gate first, membership read unfiltered. The merged
      # set below always carries the machine's own placement, so this gate reads
      # the submission only: an edit that names no placement asks nothing.
      validate_placement!(attr)
      attr.delete :start

      # The machine's own fog attribute map, with the submission merged over
      # it. Completeness (validate_vm) is decided on the whole, so a raw-API
      # edit that names one setting carries the machine's memory and CPUs
      # instead of raising "VM lacks memory"; every WRITE still happens only
      # for keys the submission actually named, so an omitted notes or
      # dynamic_memory_enabled keeps its value rather than taking the blank of
      # an absent form field. The merge source is the model find_vm_by_uuid
      # already fetched — a save adds no endpoint read.
      vm = find_vm_by_uuid(uuid)
      merged = vm.attributes.merge(attr)
      merged.delete(:start)

      validate_vm(merged)
      validate_interfaces(merged)
      validate_volumes(merged)

      vm.processor_count = merged[:processor_count].to_i if attr.key?(:processor_count)
      vm.notes = merged[:notes].presence if attr.key?(:notes)
      if attr.key?(:dynamic_memory_enabled)
        vm.dynamic_memory_enabled = Foreman::Cast.to_bool(merged[:dynamic_memory_enabled])
        if vm.dynamic_memory_enabled
          vm.memory_minimum = merged[:memory_minimum].to_i
          vm.memory_maximum = merged[:memory_maximum].to_i
        end
      end
      if vm.generation == :UEFI && merged[:tpm_enabled].present? && attr.key?(:tpm_enabled)
        security = vm.security
        security.tpm_enabled = merged[:tpm_enabled] == '1'
        security.change_key_protector :new if security.tpm_enabled && security.key_protector.nil?
        security.save
      end
      if merged[:foreman_firmware].present? && attr.key?(:foreman_firmware)
        # The generation of an existing VM can not be changed, only its secure boot setting
        apply_firmware_attributes(merged, set_generation: false)
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      elsif attr.key?(:secure_boot_enabled)
        # PLG-58: a raw-API edit that names Secure Boot without the form's
        # firmware selector used to answer 200 and change nothing (measured
        # 2026-11-27 twice): the gate above was the write's only door, and a
        # plain secure_boot_enabled PUT silently did nothing. The key's
        # presence IS the request — an explicit null included, which the
        # shared cast reads as off, the same reading every other flag in
        # this method gets. Traffic through the form or through core's own
        # round trip (vm_compute_attributes sets foreman_firmware from the
        # machine's resolved firmware) keeps riding the door above,
        # byte-unchanged: a real boolean is merged for every selector value
        # that reaches the efi gate of this plugin's generate_secure_boot_settings
        # override (uefi, uefi_secure_boot, and automatic on an
        # EFI-resolving loader); on the BIOS-resolving ones ('bios',
        # 'automatic' on a BIOS or absent loader) it answers {}, a stale
        # companion flag stands, and this cast now reads it by its rule (the
        # machine's own generation still has the last word — the setter
        # moves nothing on a BIOS machine). What newly writes is the raw-API
        # edit that names the flag and no selector: a host re-submitting a
        # persisted false after its machine was turned on out-of-band now
        # converges it back instead of silently leaving it on.
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      end

      update_interfaces(vm, merged) if attr.key?(:interfaces_attributes)
      update_volumes(vm, merged) if attr.key?(:volumes_attributes)
      vm.save if vm.dirty?
      # PLG-36: the Preferred owners list the edit form submitted, applied
      # after the machine's own save and with its own honest silences and
      # refusals (see apply_preferred_owners). It rides AFTER vm.save so a
      # refused setting fails the save carrying the cluster's words, never
      # leaving the CPU/memory edit half-written on the machine.
      apply_preferred_owners(vm, attr[:preferred_owners]) if attr.key?(:preferred_owners)
      vm
    end

    # Core's find_vm_by_uuid asks the endpoint for the machine, and Get-VM answers
    # for the machines registered on the machine it ran on and nothing else. That is
    # enough on a stand-alone host; on a cluster it goes stale the moment a role
    # moves — the machine is the same GUID, it is just on another node now, and the
    # endpoint can no longer see it. Every action on a machine starts with this
    # lookup, so when the endpoint's answer fails, ask the cluster which node owns
    # the machine and ask that node. Whatever the endpoint says stands.
    def find_vm_by_uuid(uuid)
      # The URL VM id is a view-permission surface, and fog's Servers#get sends
      # any non-GUID identifier down its name path — straight into the builder
      # sink. GUID-only, before super, before the cluster-owner lookup.
      ForemanHyperv::InputValidation.validate_id!(uuid)
      super
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError => e
      vm = vm_from_cluster_owner(uuid)
      raise e unless vm

      vm
    end

    def destroy_vm(uuid)
      # PLG-15c opened destroy for proven-stand-alone machines; PLG-22
      # enables it. The lookup still comes first (the gate and the teardown
      # decide on the machine fog reported), the id is still validated before
      # anything else, and a fog that answers no machine at all is still the
      # same nothing the rescue answers "done" for.
      ForemanHyperv::InputValidation.validate_id!(uuid)
      vm = find_vm_by_uuid(uuid)
      return true if vm.nil?

      # The enabled era: the classification reads are still made and still
      # refuse an unknown — but a clustered answer is now a shape, not a
      # refusal: un-cluster the machine first, then delete. Everything
      # decidable is decided BEFORE anything is mutated — the folder verdict
      # and each drive's file verdict — so a destroy whose decisions could not
      # be read keeps exactly the pieces it could not decide, not a
      # half-torn-down machine guessing the rest.
      state = standalone_destroy_state(vm)
      raise ForemanHyperv::OperationRefused, DESTROY_INDETERMINATE_REFUSAL if state == :indeterminate
      # The enablement unlocks CLUSTERED machines; a stand-alone-proven
      # endpoint wearing someone else's machine name is still per-node
      # addressing, and that stays PLG-5b's, refusing with the same sentence
      # as before: an enabled plugin does not stretch further than its own
      # reviewed unlocks.
      raise ForemanHyperv::OperationRefused, DESTROY_SELF_RUNG_REFUSAL if state == :not_self

      # PLG-39 (review F1): the role decision is made on the machine's TRI-STATE
      # answer, not the boolean collapse. vm.clustered? answers false both when
      # the cluster said "no role" and when the probe could not be asked at all
      # (fog's supports_clusters? flattens any transport error into "not a
      # cluster endpoint", which collapses cluster_role to nil) — and on an
      # endpoint already classified :clustered, that collapse silently skipped
      # the role removal while the destroy deleted the disks, leaving the
      # cluster holding a role for a deleted machine. So: unknown REFUSES the
      # destroy before anything is mutated, "no role" is an answer and skips,
      # "role" removes. A machine classified :standalone was proven to have no
      # cluster to ask, so its answer is false without a read. A fog whose
      # answer raises (fog propagates classification errors) stops the destroy
      # here too — before stop, detach, or delete.
      role_answer =
        if state == :clustered
          answer = vm.is_clustered
          raise ForemanHyperv::OperationRefused, DESTROY_ROLE_UNKNOWN_REFUSAL if answer.nil?

          answer
        else
          false
        end

      # The roots and the machine-folder attribution are the destroy's
      # per-decision reads: computed once here and handed to every drive
      # check below, not re-read per disk.
      roots = storage_roots
      machine_folder = folder_deletion_path(vm, roots: roots)
      # The chain question runs while everything is intact: fog's wire guard
      # refuses a parent under children too, but only half a teardown in.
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
          # The folder delete recurses. A file this destroy refused to delete
          # must not be taken by the recursion it inherits — that is the same
          # silent wrong-thing in a new costume — so a kept file inside the
          # machine's folder keeps the folder too.
          logger.warn "The disk file #{hdd.path} of #{vm.name} stays, and its folder with it: " \
                      'a folder delete that recurses over a file this destroy refused is not a verdict'
          folder_delete = false
        end
        drive_deletes << [hdd, delete_file]
      end

      vm.stop(turn_off: true) unless vm.state == :Off
      # The role only when the cluster ANSWERED one for this machine (the
      # tri-state decision above): fog's removal asserts a matching role
      # before it deletes anything, and a machine the cluster answered no role
      # for has nothing to release. A cluster that will not give the role up
      # stops the destroy here — the machine and every file are still there.
      remove_cluster_role(vm) if role_answer
      begin
        if vm.respond_to?(:teardown)
          delete_vhd_paths = drive_deletes.select { |_h, del| del }.map { |h, _| h.path }.compact
          vm.teardown(delete_vhd_paths: delete_vhd_paths, underlying: folder_delete)
        else
          drive_deletes.each { |hdd, delete_file| hdd.destroy(underlying: delete_file) }
          vm.destroy(underlying: folder_delete)
        end
      rescue Fog::Hyperv::Errors::UnsafeDeletion => e
        # The fog-side attribution read kept the config folder: retry the
        # teardown keeping every file, so nothing half-deletes.
        logger.warn "Keeping config folder of #{vm.name}: #{e.message}"
        if vm.respond_to?(:teardown)
          delete_vhd_paths = drive_deletes.select { |_h, del| del }.map { |h, _| h.path }.compact
          vm.teardown(delete_vhd_paths: delete_vhd_paths, underlying: false)
        else
          vm.destroy(underlying: false)
        end
      end
      true
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      # if the VM does not exists, we don't really care.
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

    # def console(uuid)
    #   vm = find_vm_by_uuid(uuid)
    #
    #   {
    #     type: 'rdp',
    #     host: vm.computer.fully_qualified_domain_name,
    #   }
    # end

    def new_interface(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :nic)
      Fog::Hyperv::Compute::NetworkAdapter.new attr
    end

    def new_volume(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :hdd)
      basename = attr.delete(:basename) { 'Disk' }
      size = attr.delete(:size)

      vhd = client.vhds.new({ basename: basename, size: size }.compact)
      Fog::Hyperv::Compute::HardDrive.new vhd: vhd, **attr
    end

    # No caller in this plugin, and the fog model's mass-assign is raw, so this
    # is validated rather than deleted: a core form or API surface that grows a
    # cdrom path today would otherwise walk straight past every guard the other
    # seven sites have.
    def new_cdrom(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :dvd)
      Fog::Hyperv::Compute::DvdDrive.new attr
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
        :notes, :processor_count
      )
      attr[:foreman_firmware] = vm.foreman_firmware_type
      attr[:tpm_enabled] = vm.tpm_enabled
      # PLG-36: the current preferred-owners list, when the control could be
      # honestly offered (see cluster_preferred_owners_for for the refuses).
      # This is what makes core's change-detect SEE an owners-only edit at
      # all: it compares this fresh read against the submitted form, and a
      # key missing here on both sides round-trips as "not submitted".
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
        interface_attrs = {
          mac: interface.mac,
          compute_attributes: interface.compute_attributes
        }
        [index.to_s, interface_attrs]
      end
      vm_attrs
    end

    # On a cluster the instance list is the CLUSTER's inventory. Core builds it
    # from the endpoint's fog collection, and Get-VM answers only for the
    # machines registered on the node it ran on — a clustered machine owned by
    # another node was invisible to the page (measured: a machine created for
    # acceptance never appeared in the list meant to clean it up). Actions
    # already route per machine through the cluster's owner answer; the listing
    # gets the same reach, and the first listing of a request starts the
    # pipeline — probe, node list and the endpoint's rows run concurrently on
    # their own fresh clients, and this same request's gate and listing CONSUME
    # them, turning a page's sequential cold-hop SUM into its slowest single
    # hop. A stand-alone endpoint keeps the bare fog collection, verbatim, the
    # speculative reads silently discarded — and once a stored verdict has
    # already answered stand-alone, the listing starts no speculative read at
    # all: on a stand-alone endpoint no cluster read can ever change the
    # answer, so the page pays zero cluster hops.
    def vms(attrs = {})
      launch_listing_pipeline unless instance_variable_defined?(:@listing_pipeline) || cached_cluster_verdict == false

      return client.servers(attrs) unless cluster_endpoint?

      ClusterNodeServers.new(self, pipeline: @listing_pipeline)
    end

    protected

    # Start the speculative endpoint-side reads, once per resource instance
    # (one page load). A pipeline that cannot start is nil, and a nil pipeline
    # is today's sequential page — no read is lost, only the overlap. The block
    # is the fourth hop's body — the cluster role listing — started on its own
    # fresh client the moment the probe answers CLUSTER; the role index the
    # render consumes is that answer, so the page never dials a second probe or
    # a second roles read.
    def launch_listing_pipeline
      @listing_pipeline = ListingPipeline.start(self) do |roles_client|
        pipelined_role_read(roles_client)
      end
    end

    # The node that answered the read. Printed for stand-alone machines, where
    # the answering node IS the owner; never called an owner elsewhere —
    # computer_name is the reader and goes stale on a live move.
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

    # Hyper-V has no firmware setting of its own: generation 1 VMs boot from BIOS,
    # generation 2 VMs from UEFI. Let Foreman resolve the firmware that was selected
    # for the host (including the PXE loader based 'automatic' firmware) and turn it
    # into the generation the VM has to be created with, along with the secure boot
    # settings that belong to the firmware.
    def apply_firmware_attributes(attr, set_generation: true)
      firmware_type = attr.delete(:firmware_type).to_s
      attr.merge!(process_firmware_attributes(attr[:foreman_firmware], firmware_type, attr[:provision_method]))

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
        case compute[:vlan_operation_mode].to_s
        when '', 'Untagged'
          # An API-built host's NIC carries no Hyper-V compute attributes at
          # all (only the VM form's partial renders the mode select), and a
          # NIC that never spoke VLAN carries no VLAN intent: no VLAN
          # settings to verify, same as an explicit Untagged. A NON-blank
          # unknown value still lands in the else below and stays loud.
        when 'Access'
          raise Foreman::Exception, _('Interface is missing access VLAN') unless compute[:access_vlan_id].to_i.positive?
        when 'Trunk'
          raise Foreman::Exception, _('Interface is missing native VLAN') unless compute[:native_vlan_id].to_i.positive?
          raise Foreman::Exception, _('Interface is missing allowed VLANs') if compute[:allowed_vlan_ids].blank?
        when 'Private'
          unless compute[:primary_vlan_id].to_i.positive?
            raise Foreman::Exception, _('Interface is missing primary VLAN')
          end

          case compute[:vlan_private_mode].to_s
          when 'Promiscuous'
            if compute[:secondary_vlan_ids].blank?
              raise Foreman::Exception,
                    _('Interface is missing secondary VLANs')
            end
          else
            unless compute[:secondary_vlan_id].to_i.positive?
              raise Foreman::Exception,
                    _('Interface is missing secondary VLAN')
            end
          end
        else
          raise Foreman::Exception, _('Interface has unknown VLAN mode')
        end
      end
    end

    # PLG-26: a switch named by GUID is named for ONE node — the endpoint whose
    # list produced the id — while a virtual switch exists per node, the same
    # name being a different switch with a different GUID on every one of them
    # (measured twice, 28 and 33.3's E12b: a foreign GUID does not answer
    # empty, it RAISES "No Ethernet switch could be found matching the
    # specified criteria" on the node that lacks it). The name is what the
    # nodes share: this resource's network list offers only switches every
    # node answers by name, so the endpoint's GUID is translated back to that
    # name and the id dropped — fog then dials Get-VMSwitch -Name on the node
    # the machine actually lives on, which answers for that node's own switch
    # of that name. A GUID the endpoint's own list does not carry names a
    # switch missing even there: it rides on untouched, and the loud error it
    # earns is the honest answer, not a silent name miss.
    def resolve_nic_switch(iface)
      guid = iface[:switch_id].presence
      return iface unless guid

      shared = switches(nil).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }
      return iface unless shared

      iface.merge(switch_name: shared.name).except(:switch_id)
    end

    def create_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      logger.debug "Creating interfaces with: #{interfaces}"

      first_provisioned = false
      interfaces.each do |iface|
        # The VM is pre-created with one NIC regardless of given creation options, so configure that one first
        nic = vm.network_adapters.first unless first_provisioned
        first_provisioned = true

        nic ||= vm.network_adapters.new
        resolve_nic_switch(iface.except(:identity, :ip, :ip6)).each do |k, v|
          nic.send(:"#{k}=", v.presence)
        end
        # nic.is_legacy = Foreman::Cast.to_bool(iface[:is_legacy]) if
        #   vm.generation == :BIOS && iface[:is_legacy].present?
        nic.save
      end

      if vm.network_adapters.all(_return_fields: %i[dynamic_mac_address_enabled])
           .any?(&:dynamic_mac_address_enabled)
        assign_static_macs(vm)
      end
    end

    # A brand-new synthetic adapter starts dynamic, and the old path ran the
    # machine once to let the hypervisor populate the MAC before pinning it:
    # that restart fires PXE attempts on a Gen2 machine before the build is
    # recorded, and pays two shells every create. The adapters are assigned
    # static MACs from the host's own administered range instead. The listener
    # — not the plugin — owns the set of MACs in use and refuses a duplicate
    # at write time, so the candidate walk steps through the range, skipping
    # MACs this machine's other adapters already carry. A NIC whose walk is
    # exhausted stays dynamic; if any NIC is still dynamic at the end, the
    # measured populate-by-restart cycle finishes the job exactly as before.
    def assign_static_macs(vm)
      bounds = hypervisor_mac_range
      if bounds.nil?
        logger.warn 'The host MAC range did not answer; new adapters take the populate-by-restart path'
        return populate_macs_by_restart(vm)
      end

      min, max = bounds
      span = max - min + 1
      step = [span / MAC_ASSIGN_ATTEMPTS, 1].max
      taken = vm.network_adapters
                .all(_return_fields: %i[mac_address])
                .filter_map { |nic| nic.mac_address.to_s.delete(':').upcase.presence }
      walk = 0

      vm.network_adapters.reload.each do |nic|
        next unless nic.dynamic_mac_address_enabled

        MAC_ASSIGN_ATTEMPTS.times do
          candidate = format('%012X', min + (walk * step % span))
          walk += 1
          next if taken.include?(candidate)

          nic.dynamic_mac_address_enabled = false
          nic.mac_address = candidate
          nic.save
          taken << candidate
          break
        rescue StandardError => e
          # A refusal is the host saying no to this candidate, not to the
          # machine: the walk moves on.
          logger.warn "The Hyper-V listener refused MAC #{candidate} for a new adapter: #{e.class}"
        end
      end

      return unless vm.network_adapters.reload.any?(&:dynamic_mac_address_enabled)

      populate_macs_by_restart(vm)
    end

    # The pre-assignment answer, kept whole as the fallback: run the machine
    # once so the hypervisor populates the dynamic MACs, then pin them by
    # switching the dynamic flag off.
    def populate_macs_by_restart(vm)
      vm.start
      vm.stop turn_off: true

      vm.network_adapters.reload.each do |nic|
        nic.dynamic_mac_address_enabled = false
        nic.save if nic.dirty?
      end
    end

    # The host's administered MAC range as integers, or nil when the host
    # model does not answer it: a bound that is not twelve hex digits is not
    # a bound.
    def hypervisor_mac_range
      host = hypervisor
      min = host.mac_address_minimum.to_s.delete(':').upcase
      max = host.mac_address_maximum.to_s.delete(':').upcase
      return nil unless /\A\h{12}\z/.match?(min) && /\A\h{12}\z/.match?(max)

      [min.to_i(16), max.to_i(16)]
    rescue StandardError => e
      logger.warn "The host MAC range read failed: #{e.class}"
      nil
    end

    def update_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      logger.debug "Updating interfaces with: #{interfaces}"

      interfaces.each do |interface|
        compute = resolve_nic_switch(interface[:compute_attributes])
        if compute[:identity].present?
          nic = vm.network_adapters.get compute[:identity]
          if interface[:_destroy] == '1'
            nic.destroy
          else
            compute.each do |k, v|
              nic.send(:"#{k}=", v.presence)
            end
            nic.mac ||= interface[:mac].presence
            nic.save
          end
        elsif interface[:_destroy] != '1'
          nic = vm.network_adapters.new
          compute.each do |k, v|
            nic.send(:"#{k}=", v.presence)
          end
          nic.mac ||= interface[:mac].presence
          nic.save
        end
      end
    end

    def validate_volumes(attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |vol| vol[:_delete] == '1' }
      volumes.each do |vol|
        raise Foreman::Exception, _('Volume lacks name') if vol[:basename].blank?
        if vol[:basename] =~ /\.vhd[sx]?$/
          raise Foreman::Exception, _('Volume name should not include a file extension')
        end
        raise Foreman::Exception, _('Volume lacks size') unless vol[:size_bytes].to_i.positive?
      end
      return unless volumes.group_by { |vol| vol[:basename].downcase }.any? { |_k, v| v.many? }

      raise Foreman::Exception, _('Volume names need to be unique')
    end

    def create_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      logger.debug "Creating volumes with: #{volumes}"
      volumes.each do |vol|
        # vm.vhds is fog-hyperv's own collection association: the collection
        # (and every machine built from it) is bound to THIS machine — the
        # trace measured the vhd's vm is the very model create_vm holds — so
        # fog's refused join (FOG-17) composes the disk folder from the
        # placement that model carries.
        vhd = vm.vhds.create basename: vol[:basename], size: vol[:size_bytes].to_i
        vm.hard_drives.create vhd: vhd
      end
    end

    def update_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      logger.debug "Updating volumes with: #{volumes}"
      # One drive listing, one root read, one folder verdict: every decision
      # below consumes these rather than re-asking the endpoint per disk.
      drives_by_id = vm.hard_drives.index_by(&:id)
      roots = storage_roots
      machine_folder = folder_deletion_path(vm, roots: roots)
      # Every requested disk removal is DECIDED before any of them is
      # executed — an explicit removal that cannot prove its file safe refuses
      # the whole edit up front, rather than deleting two disks and refusing
      # on the third. The call-site rule below is the attribution half.
      deletions = volumes.filter_map do |volume|
        next unless volume[:id].present? && volume[:_delete] == '1'

        hd = drives_by_id[volume[:id]]
        unless drive_deletion_allowed?(vm, hd, roots: roots, machine_folder: machine_folder)
          raise ForemanHyperv::OperationRefused, DISK_UNATTRIBUTED_REFUSAL
        end

        hd
      end
      deletions.each { |hd| hd.destroy(underlying: true) }

      kept = volumes.select { |volume| volume[:id].present? && volume[:_delete] != '1' }
      current_sizes = batch_vhd_sizes(vm, kept.filter_map { |volume| drives_by_id[volume[:id]]&.path })
      volumes.each do |volume|
        if volume[:id].present?
          next if volume[:_delete] == '1'

          hd = drives_by_id[volume[:id]]
          new_size = volume[:size_bytes].to_i
          current_size = current_sizes[hd.path.to_s.downcase] || hd.vhd&.size
          # Hyper-V grows a disk but never shrinks it, so only a real grow
          # asks the wire; a batch read that missed the path falls back to
          # the per-disk fog answer.
          next unless new_size.positive? && current_size && new_size > current_size

          vhd = hd.vhd
          vhd.size = new_size
          vhd.save
        elsif volume[:_delete] != '1'
          vhd = vm.vhds.create basename: volume[:basename], size: volume[:size_bytes].to_i
          vm.hard_drives.create path: vhd.path
        end
      end
    end

    # The current VHD sizes as one wire round trip (downcased path => bytes).
    # A service that cannot run a script, a script that does not answer, or a
    # path the batch skipped all fall through to the caller's per-disk read.
    def batch_vhd_sizes(vm, paths)
      return {} if paths.blank?
      return {} unless vm.service.respond_to?(:run_cmd)

      quoted = paths.map { |path| Fog::Hyperv::Utils::PsQuote.quote(path.to_s) }.join(', ')
      script = "try { Get-VHD -Path #{quoted} -ErrorAction Stop | " \
               'ForEach-Object { $_.Path + "|" + $_.Size } } catch { }'
      out = vm.service.run_cmd(script, _skip_json: true)&.stdout.to_s
      out.each_line.filter_map do |line|
        path, size = line.strip.split('|', 2)
        next if path.blank? || size.blank?

        [path.downcase, size.to_i]
      end.to_h
    rescue StandardError => e
      logger.warn "The batch VHD size read failed for #{vm.name}: #{e.class}"
      {}
    end
    private :batch_vhd_sizes
  end
end
