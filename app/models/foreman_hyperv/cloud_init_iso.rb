# frozen_string_literal: true

require 'tempfile'

module ForemanHyperv
  # A minimal NoCloud ISO-9660 image, written without external ISO tools.
  module CloudInitIso
    SECTOR_SIZE = 2048
    L_PATH_SECTOR = 18
    M_PATH_SECTOR = 19
    ROOT_SECTOR = 20
    PATH_TABLE_SIZE = 10

    module_function

    def build(instance_id:, hostname:, user_data:, output_path:)
      image = image_bytes(instance_id: instance_id, hostname: hostname, user_data: user_data)
      Tempfile.create(['.cloud-init-', '.iso'], File.dirname(output_path.to_s)) do |file|
        file.binmode
        file.write(image)
        file.flush
        file.fsync
        file.close
        File.rename(file.path, output_path.to_s)
      end
      output_path
    end

    def image_bytes(instance_id:, hostname:, user_data:)
      now = Time.now.utc
      meta = "instance-id: #{instance_id}\nlocal-hostname: #{hostname}\n".b
      user = user_data.to_s.b
      meta_extent = ROOT_SECTOR + 1
      user_extent = meta_extent + data_sectors(meta)
      total_sectors = user_extent + data_sectors(user)
      image = zero_sector * total_sectors
      write_sector(image, 16, primary_descriptor(total_sectors, now))
      write_sector(image, 17, descriptor_terminator)
      write_sector(image, L_PATH_SECTOR, path_table(ROOT_SECTOR, :little))
      write_sector(image, M_PATH_SECTOR, path_table(ROOT_SECTOR, :big))
      write_sector(image, ROOT_SECTOR,
                   root_directory(meta_extent, user_extent, meta.bytesize, user.bytesize, now))
      write_sector(image, meta_extent, meta)
      write_sector(image, user_extent, user)
      image
    end

    def primary_descriptor(total_sectors, now)
      sector = zero_sector
      write_at(sector, 0, "\x01")
      write_at(sector, 1, 'CD001')
      write_at(sector, 6, "\x01")
      write_at(sector, 8, padded('FOREMAN', 32))
      write_at(sector, 40, padded('CIDATA', 32))
      write_at(sector, 80, both32(total_sectors))
      write_at(sector, 120, both16(1))
      write_at(sector, 124, both16(1))
      write_at(sector, 128, both16(SECTOR_SIZE))
      write_at(sector, 132, both32(PATH_TABLE_SIZE))
      write_at(sector, 140, [L_PATH_SECTOR].pack('V'))
      write_at(sector, 148, [M_PATH_SECTOR].pack('N'))
      root_record = directory_record(ROOT_SECTOR, SECTOR_SIZE, 2, "\0", recording_date(now))
      write_at(sector, 156, root_record)
      [190, 318, 446, 574].each { |offset| write_at(sector, offset, ' ' * 128) }
      [702, 739, 776].each { |offset| write_at(sector, offset, ' ' * 37) }
      date = volume_date(now)
      [813, 830, 847, 864].each { |offset| write_at(sector, offset, date) }
      write_at(sector, 881, "\x01")
      write_at(sector, 883, ' ' * 513)
      sector
    end

    def descriptor_terminator
      sector = zero_sector
      write_at(sector, 0, "\xFF".b)
      write_at(sector, 1, 'CD001')
      write_at(sector, 6, "\x01")
      sector
    end

    def path_table(extent, endian)
      extent_format = endian == :little ? 'V' : 'N'
      parent_format = endian == :little ? 'v' : 'n'
      [[1, 0].pack('C2'), [extent].pack(extent_format), [1].pack(parent_format), "\0\0"].join.b
    end

    def root_directory(meta_extent, user_extent, meta_length, user_length, now)
      date = recording_date(now)
      entries = [
        directory_record(ROOT_SECTOR, SECTOR_SIZE, 2, "\0", date),
        directory_record(ROOT_SECTOR, SECTOR_SIZE, 2, "\1", date),
        directory_record(meta_extent, meta_length, 0, 'META-DATA;1', date),
        directory_record(user_extent, user_length, 0, 'USER-DATA;1', date)
      ]
      entries.join.b.ljust(SECTOR_SIZE, "\0")
    end

    def directory_record(extent, length, flags, file_id, date)
      id = file_id.b
      record_length = 33 + id.bytesize
      record_length += 1 if record_length.odd?
      record = [[record_length].pack('C'), "\0", both32(extent), both32(length), date,
                [flags].pack('C'), "\0\0", both16(1), [id.bytesize].pack('C'), id].join.b
      record << "\0" if record.bytesize.odd?
      record
    end

    def data_sectors(bytes)
      [(bytes.bytesize + SECTOR_SIZE - 1) / SECTOR_SIZE, 1].max
    end

    def zero_sector
      "\0".b * SECTOR_SIZE
    end

    def write_sector(image, sector, bytes)
      write_at(image, sector * SECTOR_SIZE, bytes.b.ljust(SECTOR_SIZE, "\0"))
    end

    def write_at(target, offset, bytes)
      target[offset, bytes.bytesize] = bytes.b
    end

    def both16(value)
      [value].pack('v') + [value].pack('n')
    end

    def both32(value)
      [value].pack('V') + [value].pack('N')
    end

    def padded(value, length)
      value.to_s.b.byteslice(0, length).ljust(length, ' ')
    end

    def recording_date(time)
      [time.year - 1900, time.month, time.day, time.hour, time.min, time.sec, 0].pack('C7')
    end

    def volume_date(time)
      "#{time.strftime('%Y%m%d%H%M%S')}00\x00".b
    end
  end
end
