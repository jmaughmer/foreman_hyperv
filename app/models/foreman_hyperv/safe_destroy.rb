# frozen_string_literal: true

module ForemanHyperv
  # What a destroy may delete, proven from reads rather than from names.
  # Unregistering a machine leaves its files on the host, and the two obvious
  # cleanup rules are both wrong: a folder whose name merely ENDS with the
  # machine's name is not that machine's folder (a suffix match once removed
  # the WRONG folder, recursively), and a recursive delete on Windows PowerShell
  # 5.1 descends through child junctions and deletes the TARGET's contents.
  # Every answer here comes from what the hypervisor reported — config root,
  # disk root, shared volumes — plus the destroy's combined classification
  # pre-flight. A read that cannot be had answers keep: a left-behind file is a
  # Remove-Item an operator can still make; a wrong delete is not. Included
  # into Hyperv.
  module SafeDestroy
    # The checkpoint pre-flight: one read, fixed verdict words. -ErrorAction
    # Stop inside the try means a failing read lands in the catch and answers
    # UNKNOWN — the fail-open silence of SilentlyContinue would answer ABSENT
    # with a machine whose snapshots were never counted.
    # Get-VMSnapshot has no -VMId parameter, so resolve the VM by GUID first.
    CHECKPOINT_PREFLIGHT_SCRIPT = 'try { $hvVm = Get-VM -Id %<id>s -ErrorAction Stop; ' \
                                  '$hvSnaps = @(Get-VMSnapshot -VM $hvVm -ErrorAction Stop); ' \
                                  "if ($hvSnaps.Count -gt 0) { \"PRESENT:$($hvSnaps.Count)\" } else { 'ABSENT' } } " \
                                  "catch { 'UNKNOWN' }"

    private

    # --- the two-root folder rule -------------------------------------------------

    # The roots a machine's files may provably live under, from the endpoint's
    # own reports: the config root, the disk root (measured ≠ the config root),
    # and every shared volume of the endpoint's cluster. Nothing the user typed
    # is in this list; a root that cannot be read is simply not a root, and
    # attribution against it fails closed.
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

    # Windows paths, made comparable: slashes to backslashes, repeated and
    # trailing separators trimmed (a root `C:\VMs\` and a path `C:\VMs\vm1`
    # are the same folder). Case is NOT folded here — the consuming
    # comparisons fold as they compare, so the value stays quotable to an operator.
    def normalize_windows_path(path)
      path.to_s.tr('/', '\\').gsub(/\\{2,}/, '\\').sub(/\\\z/, '')
    end

    # The folder a machine's config lives in, deleted with the machine only
    # when BOTH the string rule below and the wire pre-flight say so — kept
    # apart so the rollback decision and the pre-flight gate read the same
    # rule, and a refused path never reaches the pre-flight script at all.
    # One decision per destroy: `roots` lets the caller compute the roots once
    # and hand them to every attribution in the walk, instead of re-reading
    # the endpoint's roots and shared volumes per disk.
    def folder_deletion_path(vm, roots: nil)
      name = vm.name.to_s
      path = normalize_windows_path(vm.path)
      return nil if name.empty? || path.empty?

      # The name shape a filesystem read could tie back: no path or wildcard
      # characters, no control or non-printing characters, no traversal segment
      # (`..` anywhere), no trailing `.` or space (Windows trims them and the
      # trimmed folder is not provably the named one). A single dot inside is legal.
      return nil unless name.match?(%r{\A[^\\/:*?"<>|\x00-\x1f](?:[^\\/:*?"<>|\x00-\x1f]| )*[^\\/:*?"<>|\x00-\x1f]?\z})
      return nil if name.include?('..') || name.match?(/[. ]\z/)
      return nil unless name.length <= 255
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

    # Does this machine carry checkpoints — or can the read not be asked? Only
    # :absent licenses the destroy; :present says why, and :unknown refuses: a
    # chain that cannot be seen cannot be proven absent. The gate's combined
    # pre-flight already counted the chain on the same round trip it classified
    # the endpoint, so its cached answer is consumed here rather than asked
    # twice; only a destroy whose pre-flight never ran (a machine that decided
    # the classification before the pre-flight was asked) reaches the live read.
    # The live read rides the machine's node-scoped service where it has one,
    # the resource's client otherwise — the routing the role removal runs on.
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

    # A create rollback's folder verdict: the machine's own folder per the
    # two-root rule, kept if any disk file still lives inside — the rollback
    # detached every drive without deciding any file, so an attached
    # pre-existing disk is a survivor by definition.
    def rollback_folder_delete?(vm)
      machine_folder = folder_deletion_path(vm)
      return false unless machine_folder

      survivor = vm.hard_drives.any? { |hdd| file_lives_in?(hdd, machine_folder) }
      if survivor
        logger.warn "The config folder of #{vm.name} keeps itself: a disk file still lives in it, " \
                    'and the rollback detached rather than decided it'
        false
      else
        true
      end
    end

    # "SOMEWHERE INSIDE the machine folder" counts — any level deeper: the
    # default layout puts disks one level down, and the folder delete RECURSES,
    # so a file this destroy refused at any depth must keep the folder or
    # Remove-Item -Recurse takes exactly the disk the survivor rule refused. A
    # sibling "vm02-backup" does NOT count: containment is by path level.
    def file_lives_in?(hdd, folder)
      # Normalize BEFORE splitting: drive_deletion_allowed? reads slash paths as
      # the same path, so containment must not see a "C:/…" disk as one element —
      # the pre-fix raw split made a refused disk "outside" and the recursion
      # took it (measured before the fix).
      full = normalize_windows_path(hdd.path)
      parent = normalize_windows_path(full.split('\\')[0..-2]&.join('\\'))
      folder = normalize_windows_path(folder.to_s)
      return false if parent.empty? || folder.empty?

      parent.casecmp(folder).zero? || parent.downcase.start_with?("#{folder.downcase}\\")
    end

    # --- the drive rule (call-site path check) ------------------------------------

    # A disk file is deleted (not just detached) only when its path is
    # attributable to this machine, across exactly four layouts: the parent IS
    # the attributed machine folder; the parent is INSIDE it at any depth (the
    # default `Virtual Hard Disks\` subfolder); the parent is directly one of
    # the hypervisor-named roots; or the parent is a folder NAMED FOR THE
    # MACHINE directly under such a root (the stand-alone default whose refused
    # disks were the orphans this rule exists to prevent). No traversal or
    # short-name segment in any arm. A destroy whose disk cannot be proven
    # unshared detaches and leaves the file: an orphan is recoverable.
    # `roots` and `machine_folder` are the per-destroy decision seam: a caller
    # walking every drive computes both once and hands them to each check, so
    # the endpoint's roots and folder attribution are read once per destroy
    # rather than once per disk.
    def drive_deletion_allowed?(vm, hdd, roots: nil, machine_folder: :unset)
      path = normalize_windows_path(hdd.path)
      return false if path.empty?
      return false if path.split('\\').any? { |segment| segment == '..' || segment.match?(/~\d+\z/) }

      parent = normalize_windows_path(path.split('\\')[0..-2]&.join('\\'))
      roots = storage_roots if roots.nil?
      machine_folder = folder_deletion_path(vm, roots: roots) if machine_folder == :unset
      return false if roots.empty?

      attributable = parent.casecmp(machine_folder.to_s).zero? ||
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

    # Any directory strictly inside another, at whatever depth — the same
    # containment by path level file_lives_in? runs, for the parent folders
    # of a disk rather than the file: "C:\VMs\vm1\Virtual Hard Disks" is
    # inside "C:\VMs\vm1", a sibling "C:\VMs\vm1-backup" spelled alike is not.
    def folder_holds?(folder, candidate)
      folder = normalize_windows_path(folder.to_s)
      candidate = normalize_windows_path(candidate.to_s)
      return false if folder.empty? || candidate.empty?

      candidate.downcase.start_with?("#{folder.downcase}\\")
    end

    # A folder carrying the machine's own name, directly under one of the roots
    # the hypervisor named: the stand-alone default disk layout, whose disks are
    # neither in the config folder nor directly under a root — the shape whose
    # refused deletes were the orphans.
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
