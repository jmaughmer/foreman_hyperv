# frozen_string_literal: true

module Api
  module V2
    # Core's interface calls save the interface alone. A call that concerns an adapter
    # of a Hyper-V machine is saved through the host, like PUT /hosts, so that the
    # machine changes as well, or neither does.
    module InterfacesControllerHyperv
      def create
        row = nic_interface_params
        return super unless hyperv_adapter_call?(@nested_obj, row)

        compute = row['compute_attributes'].to_h
        adapter = @nested_obj.hyperv_adapter_id(row['mac'])
        return hyperv_save_row(@nested_obj, row.merge('compute_attributes' => compute)) unless adapter

        # The machine already has this adapter, so only Foreman needs to learn about it.
        @interface = @nested_obj.interfaces.new(row.merge('compute_attributes' => compute.merge('identity' => adapter)))
        process_response @interface.save
      end

      def update
        row = nic_interface_params.merge('id' => @interface.id)
        hyperv_adapter_call?(@interface.host, row) ? hyperv_save_row(@interface.host, row) : super
      end

      def destroy
        row = { 'id' => @interface.id, '_destroy' => true }
        hyperv_adapter_call?(@interface.host, row) ? hyperv_save_row(@interface.host, row) : super
      end

      private

      def hyperv_adapter_call?(host, row)
        host.is_a?(Host::Managed) && host.hyperv_interface_call?(row)
      end

      def hyperv_save_row(host, row)
        # Core checks this after the save, when the machine has already changed.
        return deny_access unless host.authorized?(:edit_hosts)

        host.attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }
                          .with_indifferent_access
        @interface = host.interfaces.to_a.find { |nic| row['id'] ? nic.id == row['id'] : nic.new_record? }
        saved = host.save
        # The answer shows the errors of the interface, and the machine's are on the host.
        host.errors.full_messages.each { |text| @interface.errors.add(:base, text) } if @interface.errors.empty?
        process_response saved
      end
    end
  end
end
