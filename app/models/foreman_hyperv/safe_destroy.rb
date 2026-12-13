# frozen_string_literal: true

module ForemanHyperv
  # What a destroy may delete, proven from reads rather than from names.
  # Unregistering leaves the files on the host, and the two obvious cleanup rules
  # are both wrong: a folder whose name merely ENDS with the machine's name is not
  # that machine's folder, and a recursive delete on Windows PowerShell 5.1
  # descends through child junctions into the TARGET's contents. Every answer comes
  # from what the hypervisor reported; a read that cannot be had answers keep.
  module SafeDestroy
    # -ErrorAction Stop inside the try sends a failing read to the catch, so an
    # unreadable chain answers UNKNOWN rather than ABSENT. Get-VMSnapshot has no
    # -VMId parameter, so resolve the VM by GUID first.
    CHECKPOINT_PREFLIGHT_SCRIPT = 'try { $hvVm = Get-VM -Id %<id>s -ErrorAction Stop; ' \
                                  '$hvSnaps = @(Get-VMSnapshot -VM $hvVm -ErrorAction Stop); ' \
                                  "if ($hvSnaps.Count -gt 0) { \"PRESENT:$($hvSnaps.Count)\" } else { 'ABSENT' } } " \
                                  "catch { 'UNKNOWN' }"

    private

    # Roots the hypervisor named; nothing the user typed. A root that cannot be
    # read is not a root, so attribution against it fails closed.
    def storage_roots
      roots = []
      begin
        host = hypervisor
        roots << host.virtual_machine_path
        roots << host.virtual_hard_disk_path
      rescue StandardError => e
        logger.warn "The endpoint could not name its storage roots for the delete decision: #{e.class}"
      end
      begin
        clusters.each do |cluster|
          cached_shared_volumes(cluster).each do |volume|
            roots << volume.volume_path
          end
        end
      rescue StandardError => e
        logger.warn "The cluster shared volumes could not be read for the delete decision: #{e.class}"
      end
      roots.map { |root| normalize_windows_path(root) }.reject(&:empty?).uniq
    end

    # A leading UNC pair is the path's identity (\\server is not server), so
    # it survives the collapse; the body still collapses repeated separators
    # and drops a trailing one — except a drive root, which keeps it: 'D:\' is
    # not 'D:' (the bare drive names the current directory on it — a different
    # path, and a deletion target that must never be truncated into one).
    def normalize_windows_path(path)
      s = path.to_s.tr('/', '\\')
      prefix = s.start_with?('\\\\') ? '\\\\' : ''
      body = s.delete_prefix(prefix).gsub(/\\{2,}/, '\\')
      body = body.sub(/\\\z/, '') unless body.match?(/\A[A-Za-z]:\\?\z/)
      "#{prefix}#{body}"
    end

    # The machine's own config folder, or nil. `roots` lets a caller compute the
    # roots once and hand them to every attribution in the walk.
    def folder_deletion_path(vm, roots: nil)
      name = vm.name.to_s
      path = normalize_windows_path(vm.path)
      return nil if name.empty? || path.empty?

      # A name a filesystem read could tie back: no path/wildcard or control
      # characters, no traversal segment, no trailing `.` or space (Windows trims
      # them, and the trimmed folder is not provably the named one). The length
      # bound runs first: an unbounded name never reaches the character class.
      return nil unless name.length <= 255
      return nil unless name.match?(%r{\A[^\\/:*?"<>|\x00-\x1f]+\z})
      return nil if name.include?('..') || name.match?(/[. ]\z/)
      return nil if path.split('\\').any? { |segment| segment == '..' }
      return nil if path.split('\\').any? { |segment| segment.match?(/~\d+\z/) }

      folder_name = path.split('\\').last.to_s
      return nil unless folder_name.casecmp(name).zero?

      parent = normalize_windows_path(path.split('\\')[0..-2]&.join('\\'))
      return nil if parent.empty?

      roots = storage_roots if roots.nil?
      return nil if roots.empty?

      roots.any? { |root| parent.casecmp(root).zero? } ? path : nil
    end

    # Only :absent licenses the destroy; :unknown refuses — a chain that cannot be
    # seen cannot be proven absent. The pre-flight's cached answer is consumed here
    # rather than asked twice.
    def checkpoint_verdict(vm)
      cached = @preflight_checkpoints&.delete(vm.id.to_s)
      return cached unless cached.nil?

      service = vm.service || client
      answer = begin
        script = format(CHECKPOINT_PREFLIGHT_SCRIPT, id: Fog::Hyperv::Utils::PsQuote.quote(vm.id.to_s))
        service.run_cmd(script, _skip_json: true)&.stdout.to_s.strip
      rescue StandardError => e
        logger.warn "The checkpoint pre-flight read failed for #{vm.name}: #{e.class}"
        nil
      end
      return :absent if answer == 'ABSENT'
      return :present if answer.to_s.start_with?('PRESENT:')

      :unknown
    end

    # exclude_paths: files this rollback just deleted — the cached drive rows
    # still name them, and a deleted file must not keep the folder alive.
    def rollback_folder_delete?(vm, exclude_paths: [])
      machine_folder = folder_deletion_path(vm)
      return false unless machine_folder

      deleted = exclude_paths.map { |path| normalize_windows_path(path).downcase }
      survivor = vm.hard_drives.any? do |hdd|
        next false if deleted.include?(normalize_windows_path(hdd.path).downcase)

        file_lives_in?(hdd, machine_folder)
      end
      if survivor
        logger.warn "The config folder of #{vm.name} keeps itself: a disk file still lives in it, " \
                    'and the rollback detached rather than decided it'
        false
      else
        true
      end
    end

    # Containment counts at any depth, because the folder delete RECURSES; a
    # sibling folder spelled alike does not count. Normalize BEFORE splitting so a
    # slash-spelled disk is not mistaken for one element.
    def file_lives_in?(hdd, folder)
      full = normalize_windows_path(hdd.path)
      parent = normalize_windows_path(full.split('\\')[0..-2]&.join('\\'))
      folder = normalize_windows_path(folder.to_s)
      return false if parent.empty? || folder.empty?

      parent.casecmp(folder).zero? || parent.downcase.start_with?("#{folder.downcase}\\")
    end

    # A disk file is deleted (not just detached) only when its path is attributable
    # to this machine across exactly four layouts: the parent IS the machine
    # folder, is inside it at any depth, IS one of the named roots, or is a folder
    # NAMED FOR THE MACHINE directly under such a root.
    def drive_deletion_allowed?(vm, hdd, roots: nil, machine_folder: :unset)
      path = normalize_windows_path(hdd.path)
      return false if path.empty?
      return false if path.split('\\').any? { |segment| segment == '..' || segment.match?(/~\d+\z/) }

      parent = normalize_windows_path(path.split('\\')[0..-2]&.join('\\'))
      # A bare filename has no parent: with no machine_folder either, an empty
      # parent would casecmp-equal the empty folder and license an unrooted path.
      return false if parent.empty?

      roots = storage_roots if roots.nil?
      machine_folder = folder_deletion_path(vm, roots: roots) if machine_folder == :unset
      return false if roots.empty?

      attributable = (machine_folder.present? && parent.casecmp(machine_folder).zero?) ||
                     roots.any? { |root| parent.casecmp(root).zero? } ||
                     folder_holds?(machine_folder, parent) ||
                     machine_named_folder?(vm, parent, roots)
      return false unless attributable

      if hdd.support_persistent_reservations != false
        logger.warn "The disk #{path} of #{vm.name} keeps its file: its sharing state reads " \
                    "#{hdd.support_persistent_reservations.inspect}, and only a proven-absent one licenses the delete"
        return false
      end
      true
    end

    def folder_holds?(folder, candidate)
      folder = normalize_windows_path(folder.to_s)
      candidate = normalize_windows_path(candidate.to_s)
      return false if folder.empty? || candidate.empty?

      candidate.downcase.start_with?("#{folder.downcase}\\")
    end

    # The stand-alone default disk layout.
    def machine_named_folder?(vm, parent, roots)
      name = vm.name.to_s
      return false if name.empty?

      segments = parent.split('\\')
      return false if segments.size < 2

      return false unless segments.pop.casecmp(name).zero?

      grandparent = normalize_windows_path(segments.join('\\'))
      roots.any? { |root| grandparent.casecmp(root).zero? }
    end
  end
end
