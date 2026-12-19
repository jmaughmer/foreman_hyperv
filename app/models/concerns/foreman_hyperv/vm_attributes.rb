# frozen_string_literal: true

module ForemanHyperv
  # The VM attribute builders core and the forms call: the new-machine and
  # new-volume constructors, the instance defaults, the compute-attribute
  # projection, and the two nested-attribute setters.
  module VMAttributes
    extend ActiveSupport::Concern

    MEMORY_BOUNDS_REFUSAL =
      N_('Dynamic memory needs the startup memory between its minimum and maximum (%{minimum} MB .. ' \
         '%{maximum} MB); the machine\'s startup memory is %{startup} MB. Nothing was changed.')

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
      # One display-summary read hydrates the rows this projection compares
      # against (memoized per model state — the next caller rides the answer;
      # both modes answer it, and it fails open).
      vm.load_display_summary!
      attr = super.slice(
        :computer_name, :name, :generation,
        :dynamic_memory_enabled,
        :highly_available, :host_cluster_name,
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
      # The cluster's failback answer for this machine — the boolean the
      # Registration column shows — under the SAME condition the edit form
      # renders the control: a clustered machine. The key rides even when the
      # role never reported the property (nil is the honest "no answer yet",
      # and a checked box is a change from it); the SCVMM form carries its own
      # HA ask and names no failback.
      registration = scvmm_management? ? nil : vm_registration(vm, with_owners: true)
      attr[:auto_failback] = registration.auto_failback if registration&.state == :clustered
      # The machine's own placement: a blank-path create rides SCVMM's pick
      # back (the row's Location), so the disabled edit field shows where the
      # machine actually landed.
      attr[:placement_path] = vm.path if scvmm_management? && vm.path.present?
      # The current preferred-owners list, when it can be honestly offered.
      # SCVMM reads the owners from the machine's own row — the cluster's
      # role listing is the direct mechanism this path never dials.
      owners = scvmm_management? ? vm.preferred_owners : cluster_preferred_owners_for(vm)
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
        # against the submission's own nested block.
        row = { compute_attributes: interface.compute_attributes }
        # The adapter's current MAC rides normalized at the row level. The
        # submission's MAC folds onto the same key, so a MAC-only edit diffs
        # and an unchanged one never does.
        row[:mac] = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(interface.mac_address)
        [index.to_s, row]
      end
      vm_attrs
    end

    protected

    def validate_vm(attr, new: false)
      raise Foreman::Exception, _('VM lacks generation') if new && attr[:generation].blank?
      raise Foreman::Exception, _('VM lacks memory') unless attr[:memory_startup].to_i.positive?
      raise Foreman::Exception, _('VM lacks CPUs') unless attr[:processor_count].to_i.positive?

      return unless Foreman::Cast.to_bool(attr[:dynamic_memory_enabled])
      raise Foreman::Exception, _('VM lacks memory minimum') unless attr[:memory_minimum].to_i.positive?
      raise Foreman::Exception, _('VM lacks memory maximum') unless attr[:memory_maximum].to_i.positive?

      refuse_memory_out_of_bounds!(attr[:memory_startup], attr[:memory_minimum], attr[:memory_maximum])
    end

    # Hyper-V and SCVMM both refuse a startup memory outside the limits, after other changes are already made.
    def refuse_memory_out_of_bounds!(startup, minimum, maximum)
      startup, minimum, maximum = [startup, minimum, maximum].map { |bytes| bytes.to_i / 1.megabyte }
      return if startup.between?(minimum, maximum)

      raise ForemanHyperv::OperationRefused,
            format(_(MEMORY_BOUNDS_REFUSAL), minimum: minimum, maximum: maximum, startup: startup)
    end
  end
end
