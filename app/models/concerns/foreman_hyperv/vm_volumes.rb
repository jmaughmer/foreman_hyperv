# frozen_string_literal: true

require 'bigdecimal'
require 'fog/hyperv/utils/ps_quote'

module ForemanHyperv
  # The volume family: the validation gate, the create/update/delete walks
  # over volumes_attributes, the deletion-attribution questions, and the
  # batched size read.
  module VMVolumes
    MAX_SIZE_BYTES = 64.terabytes
    DECIMAL_SIZE_SHAPE = /\A\d+(?:\.\d{1,6})?\z/

    protected

    # Core and this plugin read '1', the web form's removal flag. An API client sends
    # true, so every disk and adapter row gets the one spelling here. Like core, a removed
    # disk row that names no disk is dropped.
    def nested_attributes_for(type, opts)
      rows = super
      case type.to_s
      when 'interfaces'
        rows.each { |row| row[:_destroy] = '1' if row_removal?(row) }
      when 'volumes'
        normalize_volume_size_units!(rows, remove_unit: false)
        rows.each { |row| row[:_delete] = '1' if row_removal?(row) }
        rows.reject { |row| row_removal?(row) && row[:id].blank? && row[:identity].blank? }
      else
        rows
      end
    end

    def row_removal?(row)
      Foreman::Cast.to_bool(row[:_delete]) == true || Foreman::Cast.to_bool(row[:_destroy]) == true
    end

    def volume_disk_type(value)
      name = value.to_s.strip
      return 'Dynamic' if name.empty? || name.casecmp('dynamic').zero?
      return 'Fixed' if name.casecmp('fixed').zero?

      raise Foreman::Exception, format(_('Disk type must be Dynamic or Fixed, not %{type}'), type: value)
    end

    def validate_volumes(attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
      volumes.each do |vol|
        volume_disk_type(vol[:disk_type])
        raise Foreman::Exception, _('Volume lacks name') if vol[:basename].blank?

        basename = vol[:basename].to_s
        raise Foreman::Exception, _('Volume name should not include a file extension') if basename =~ /\.vhd[sx]?\z/i
        raise Foreman::Exception, _('Volume name is not a plain file name') unless plain_filename?(basename)
        raise Foreman::Exception, _('Volume lacks size') unless vol[:size_bytes].to_i.positive?
      end
      return unless volumes.group_by { |vol| vol[:basename].downcase }.any? { |_k, v| v.many? }

      raise Foreman::Exception, _('Volume names need to be unique')
    end

    # The name is one file in the machine's folder: no path, wildcard, control character or ..,
    # and no final dot or space, which Windows drops. Dots inside are fine.
    def plain_filename?(basename)
      basename.match?(%r{\A[^\\/:*?"<>|\x00-\x1f]+\z}) && basename != '.' &&
        basename.exclude?('..') && !basename.match?(/[. ]\z/)
    end

    # Delete one VHD this call created. A failure warns with the path and
    # answers false — the file still lives, and the caller's verdict must
    # account for it staying.
    def destroy_created_vhd(vhd)
      vhd.destroy
      true
    rescue StandardError => e
      message = ForemanHyperv::Text.sanitize(e.message)
      logger.warn "Rollback could not delete the VHD #{sanitize_text(vhd.path)}: #{message}"
      false
    end

    def update_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      logger.debug { "Updating volumes with: #{volumes}" }
      drives_by_id = vm.hard_drives.index_by(&:id)
      roots = storage_roots
      machine_folder = folder_deletion_path(vm, roots: roots)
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

    # A row without a drive on the machine needs no removal.
    def requested_deletions(volumes, drives_by_id, vm, roots:, machine_folder:)
      volumes.filter_map do |volume|
        next unless volume[:id].present? && volume[:_delete] == '1'

        hd = drives_by_id[volume[:id]]
        if hd.nil?
          logger.info "Volume row #{sanitize_text(volume[:id])} is not on the machine; nothing to remove"
          next
        end
        unless drive_deletion_allowed?(vm, hd, roots: roots, machine_folder: machine_folder)
          raise ForemanHyperv::OperationRefused, Hyperv::DISK_UNATTRIBUTED_REFUSAL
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
          _('Volume %{volume} is not on the machine: a drive the endpoint does not ' \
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
      vhd_attrs = { basename: volume[:basename], size: volume[:size_bytes].to_i,
                    vhd_type: volume_disk_type(volume[:disk_type]) == 'Fixed' ? :Fixed : :Dynamic }
      storage = volume_storage(attr, volume)
      if storage
        vhd_attrs[:path] = [storage.id, vm.name, "#{volume[:basename]}.vhdx"].join('\\')
      elsif vm.path.to_s.include?('\\ClusterStorage\\')
        vhd_attrs[:path] = [vm.path.to_s.chomp('\\'), "#{volume[:basename]}.vhdx"].join('\\')
      end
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

    def normalize_volume_size_units!(rows, remove_unit: true)
      rows = rows.values if rows.respond_to?(:values)
      Array(rows).each do |row|
        next unless row.respond_to?(:key?)

        normalize_volume_size_unit!(row, remove_unit: remove_unit)
        nested = row[:compute_attributes] || row['compute_attributes']
        next unless nested.respond_to?(:key?)

        normalize_volume_size_unit!(nested, remove_unit: remove_unit)
      end
    end

    # SCVMM reads size and direct mode reads size_bytes, so a row gets both.
    # size_value + size_unit wins over legacy size_mb, which wins over raw bytes.
    def normalize_volume_size_unit!(row, remove_unit:)
      value = extract_volume_key(row, :size_value, remove_unit: remove_unit)
      unit = extract_volume_key(row, :size_unit, remove_unit: remove_unit)
      megabytes = extract_volume_key(row, :size_mb, remove_unit: remove_unit)

      if value.present?
        row[:size] = row[:size_bytes] = preserved_volume_size(row, value, unit)
      elsif megabytes.present?
        row[:size] = row[:size_bytes] = megabytes_to_bytes(megabytes)
      elsif row[:size].blank? && row[:size_bytes].present?
        row[:size] = row[:size_bytes]
      elsif row[:size_bytes].blank? && row[:size].present?
        row[:size_bytes] = row[:size]
      end
    end

    def extract_volume_key(row, sym_key, remove_unit:)
      key = row.key?(sym_key) ? sym_key : sym_key.to_s
      remove_unit ? row.delete(key) : row[key]
    end

    # An unchanged rounded form value must not shrink the disk on an untouched edit.
    def preserved_volume_size(row, value, unit)
      existing = row[:size_bytes].presence || row[:size].presence
      return volume_size_to_bytes(value, unit) unless existing.to_i.positive?

      normalized_unit = unit.to_s.strip.upcase.presence || 'GB'
      multiplier = FogExtensions::Hyperv::HardDrive::SIZE_UNIT_MULTIPLIERS[normalized_unit]
      return volume_size_to_bytes(value, unit) unless multiplier

      submitted = decimal_volume_value(value)
      formatted = (existing.to_i.to_f / multiplier).round(2)
      submitted == BigDecimal(formatted.to_s) ? existing.to_i : volume_size_to_bytes(value, unit)
    rescue ArgumentError
      volume_size_to_bytes(value, unit)
    end

    def decimal_volume_value(value)
      text = value.to_s.strip
      BigDecimal(text) if DECIMAL_SIZE_SHAPE.match?(text) && text.length <= 64
    end

    def volume_size_to_bytes(value, unit)
      normalized_unit = unit.to_s.strip.upcase
      normalized_unit = 'GB' if normalized_unit.empty?
      multiplier = FogExtensions::Hyperv::HardDrive::SIZE_UNIT_MULTIPLIERS[normalized_unit]
      return 0 unless multiplier

      decimal_size_to_bytes(value, multiplier)
    rescue ArgumentError, FloatDomainError
      0
    end

    def megabytes_to_bytes(value)
      decimal_size_to_bytes(value, 1.megabyte)
    rescue ArgumentError, FloatDomainError
      0
    end

    def decimal_size_to_bytes(value, multiplier)
      text = value.to_s.strip
      return 0 unless DECIMAL_SIZE_SHAPE.match?(text)
      return 0 if text.length > 64

      bytes = (BigDecimal(text) * multiplier).to_i
      bytes > MAX_SIZE_BYTES ? 0 : bytes
    end

    # The disk sizes in one round trip (lower-case path => bytes). A disk that cannot be read is
    # missing from the hash; nil means the whole read failed.
    def batch_vhd_sizes(vm, paths)
      return {} if paths.blank?

      quoted = paths.map { |path| Fog::Hyperv::Utils::PsQuote.quote(path.to_s) }.join(', ')
      script = "foreach ($p in @(#{quoted})) { try { $v = Get-VHD -Path " \
               '([Management.Automation.WildcardPattern]::Escape($p)) -ErrorAction Stop; ' \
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
