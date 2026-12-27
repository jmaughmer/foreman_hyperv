# frozen_string_literal: true

module ForemanHyperv
  # Pre-wire placement and fabric-membership gates for SCVMM creates.
  module ScvmmPlacementGating
    extend ActiveSupport::Concern

    PLACEMENT_BOTH_REFUSAL =
      N_('Creating through an SCVMM-managed compute resource takes ONE placement scope: a cloud xor a host ' \
         'group. Both were named; nothing was asked of the SCVMM server and nothing was created.')
    PLACEMENT_NONE_REFUSAL =
      N_('Creating through an SCVMM-managed compute resource needs a placement: a cloud, a host group, an ' \
         'explicit host, or a VM template for SCVMM to rate and pick a host from. None was named; nothing ' \
         'was asked of the SCVMM server and nothing was created.')
    HOST_SCOPE_REFUSAL =
      N_('The host %{value} does not belong to the placement scope named for the create; nothing was ' \
         'asked of the SCVMM server and nothing was created.')

    # A reference the fabric does not have.
    REFUSAL = {
      host_missing: N_('The host %{value} is not one of this fabric\'s hosts; nothing was asked of the server'),
      cloud_missing: N_('The cloud %{value} is not one of this fabric\'s clouds; nothing was attached'),
      host_group_missing: N_('The host group %{value} is not one of this fabric\'s host groups'),
      template_missing: N_('The VM template %{value} is not one of this fabric\'s VM templates; nothing ' \
                           'was created'),
      hardware_profile_missing: N_('The hardware profile %{value} is not one of this fabric\'s hardware ' \
                                   'profiles; nothing was created'),
      storage_missing: N_('The storage classification %{value} is not one of this fabric\'s storage ' \
                          'classifications; nothing was created')
    }.freeze

    private

    # The value comes from the request, so a stray % or control character is taken out of it.
    def scvmm_refusal(key, **args)
      safe = args.transform_values { |value| ForemanHyperv::Text.sanitize(value) }
      ForemanHyperv::OperationRefused.new(format(_(REFUSAL.fetch(key)), **safe))
    end

    def scvmm_validate_placement!(attr)
      cloud = attr[:cloud_id].presence
      group = attr[:host_group_id].presence
      raise ForemanHyperv::OperationRefused, format(_(PLACEMENT_BOTH_REFUSAL)) if cloud && group

      if cloud.blank? && group.blank?
        if attr[:vm_host].blank? && attr[:vm_template_id].blank?
          raise ForemanHyperv::OperationRefused, format(_(PLACEMENT_NONE_REFUSAL))
        end

        scvmm_validate_host_scope!(attr, nil, nil)
      else
        scvmm_validate_host_scope!(attr, scvmm_scope_row(:clouds, cloud), scvmm_scope_row(:host_groups, group))
      end
      scvmm_validate_fabric_memberships!(attr)
    end

    def scvmm_scope_row(section, ref)
      return nil if ref.blank?

      rows = section == :clouds ? scvmm_clouds : scvmm_host_groups
      row = scvmm_find_fabric(rows, section, ref)
      refusal = section == :clouds ? :cloud_missing : :host_group_missing
      raise scvmm_refusal(refusal, value: ref) unless row

      row
    end

    def scvmm_validate_host_scope!(attr, cloud_row, group_row)
      ref = attr[:vm_host].presence
      return unless ref

      host = scvmm_find_fabric(scvmm_hosts, :hosts, ref)
      raise scvmm_refusal(:host_missing, value: ref) unless host
      return if cloud_row.nil? && group_row.nil?

      group_ids = cloud_row ? scvmm_ids(cloud_row[:host_group_ids]) : scvmm_group_tree_ids(group_row)
      in_scope = group_ids.include?(host[:host_group_id].to_s.downcase)
      safe_ref = ForemanHyperv::Text.sanitize(ref)
      raise ForemanHyperv::OperationRefused, format(_(HOST_SCOPE_REFUSAL), value: safe_ref) unless in_scope
    end

    def scvmm_validate_fabric_memberships!(attr)
      { vm_template_id: %i[vm_templates template_missing],
        hardware_profile_id: %i[hardware_profiles hardware_profile_missing],
        storage_classification_id: %i[storage_classifications storage_missing] }.each do |key, (section, refusal)|
        ref = attr[key].presence
        next unless ref

        found = scvmm_fabric_section_row(section, ref)
        raise scvmm_refusal(refusal, value: ref) unless found
      end
    end

    def scvmm_fabric_section_row(section, ref)
      rows = case section
             when :vm_templates then scvmm_vm_templates
             when :hardware_profiles then scvmm_hardware_profiles
             else scvmm_storage_classifications
             end
      scvmm_find_fabric(rows, section, ref)
    end
  end
end
