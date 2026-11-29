# frozen_string_literal: true

module ForemanHyperv
  # What a destroy may delete, proven from reads rather than from names.
  #
  # Unregistering a Hyper-V machine leaves its files on the host, and the two
  # obvious cleanup rules are both wrong: a folder whose name merely ends with
  # the machine's name is not that machine's folder (a VM named vm stored under
  # C:\VMs\my-other-vm matched the suffix and had the WRONG folder removed,
  # recursively), and a recursive delete on Windows PowerShell 5.1 descends
  # through child junctions and deletes the TARGET's contents. So every answer
  # here comes from what the hypervisor itself reported — its config root, its
  # disk root, its shared volumes — plus one pre-flight script per folder and
  # fog's own read of a disk's sharing state. Names the user typed are never the
  # basis for a delete.
  #
  # A read that cannot be had answers keep. Deleting a file another machine may
  # be reading is unrecoverable; leaving one behind is a Remove-Item an operator
  # can still make, so the whole module fails toward the second.
  #
  # Included into ForemanHyperv::Hyperv, where every method here stays private
  # and speaks through the model: its client, its cached inventory, its logger.
  module SafeDestroy
    # The folder pre-flight, one round trip: the folder's existence, its
    # reparse/hidden attributes, and its descendants' names (recursive — the
    # config lives one level down). The tokens are fixed words, never remote
    # text beyond the child NAMES (which this parses but never re-quotes);
    # %<folder>s arrives from the string rule, already attributed and
    # single-quoted.
    # The verdict LICENSES Remove-Item -Recurse, so it must refuse everything
    # that recursion touches wrongly — on the Windows PowerShell 5.1 these
    # hosts run, that includes a CHILD junction anywhere below the folder:
    # 5.1's Remove-Item -Recurse descends into directory junctions and
    # symlinks it meets and deletes the TARGET's contents (PowerShell fixed
    # it only in 6+, PowerShell/PowerShell#621). A folder that merely holds
    # `...\vm01\iso -> D:\ISOs` therefore keeps exactly as the folder that IS
    # a junction does. The sweep runs in the same round
    # trip; no nested reparse point means the names answer proceeds. The
    # sweep rides fog's shell, which sets $ErrorActionPreference='Stop': a
    # tree the sweep cannot enumerate aborts the script before any token
    # prints, and the no-answer rule keeps the folder — the failure answer
    # is keep, never NAMES over an unreadable subtree.
    FOLDER_PREFLIGHT_SCRIPT = <<~SCRIPT
      $p = %<folder>s
      if (-not (Test-Path -LiteralPath $p)) { 'ABSENT' }
      else {
        $i = Get-Item -LiteralPath $p -Force
        if ($i.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { 'KEEP:JUNCTION' }
        elseif ($i.Attributes -band [System.IO.FileAttributes]::Hidden) { 'KEEP:HIDDEN' }
        elseif (Get-ChildItem -LiteralPath $p -Recurse -Force -Attributes ReparsePoint) { 'KEEP:NESTED-JUNCTION' }
        else { 'NAMES:' + ((Get-ChildItem -LiteralPath $p -Force -Recurse | ForEach-Object { $_.Name }) -join ';') }
      }
    SCRIPT

    # The checkpoint pre-flight: one read, fixed verdict words. -ErrorAction
    # Stop inside the try means a failing read lands in the catch and answers
    # UNKNOWN — the fail-open silence of SilentlyContinue would answer ABSENT
    # with a machine whose snapshots were never counted.
    CHECKPOINT_PREFLIGHT_SCRIPT = 'try { $hvSnaps = @(Get-VMSnapshot -VMId %<id>s -ErrorAction Stop); ' \
                                  "if ($hvSnaps.Count -gt 0) { \"PRESENT:$($hvSnaps.Count)\" } else { 'ABSENT' } } " \
                                  "catch { 'UNKNOWN' }"

    private

    # --- the two-root folder rule -------------------------------------------------

    # The roots a machine's files may provably live under, from the endpoint's
    # own reports: the config root (virtual_machine_path), the disk root
    # (virtual_hard_disk_path — the two roots the folder rule must know both
    # of, measured ≠ on the lab host), and every shared volume of the cluster
    # the endpoint belongs to (a clustered machine's config folder lives on a
    # cluster shared volume, not on either node-local root). Nothing the user
    # typed is in this list; it is what the hypervisor itself named.
    #
    # A root that cannot be read is simply not a root: attribution against a
    # missing root fails closed (no delete), exactly as a missing shared-volume
    # listing leaves a clustered machine's folder unattributed.
    # @return [Array<String>] the normalized roots
    def storage_roots
      roots = []
      begin
        host = hypervisor
        roots << host.virtual_machine_path if host.respond_to?(:virtual_machine_path)
        roots << host.virtual_hard_disk_path if host.respond_to?(:virtual_hard_disk_path)
      rescue StandardError => e
        logger.warn "The endpoint could not name its storage roots for the delete decision: #{e.class}"
      end
      begin
        clusters.each do |cluster|
          next unless cluster.respond_to?(:shared_volumes)

          cached_shared_volumes(cluster).each do |volume|
            roots << volume.volume_path if volume.respond_to?(:volume_path)
          end
        end
      rescue StandardError => e
        logger.warn "The cluster shared volumes could not be read for the delete decision: #{e.class}"
      end
      roots.map { |root| normalize_windows_path(root) }.reject(&:empty?).uniq
    end

    # Windows paths, made comparable: forward slashes to backslashes, repeated
    # separators collapsed, trailing separators trimmed (a root reported as
    # `C:\VMs\` and a path built as `C:\VMs\vm1` are the same folder). Case is
    # NOT folded here — the comparisons that consume this fold as they compare,
    # so the value stays quotable back to an operator read.
    def normalize_windows_path(path)
      path.to_s.tr('/', '\\').gsub(/\\{2,}/, '\\').sub(/\\\z/, '')
    end

    # The folder a machine's config lives in, deleted with the machine, only
    # when BOTH answers say so — the string rule below and the wire pre-flight.
    # Kept apart from it so the create-rollback decision and the pre-flight
    # gate read the same rule, and so a path the rule refuses never reaches
    # the pre-flight script at all.
    def folder_deletion_path(vm)
      name = vm.name.to_s
      path = normalize_windows_path(vm.path)
      return nil if name.empty? || path.empty?

      # The name shape a filesystem read could tie back: no path or wildcard
      # characters, no control or non-printing characters, no traversal
      # segment (`..` anywhere — the plan's red list), no trailing `.` or
      # space (Windows trims them and the trimmed folder is not provably the
      # named one). A single dot inside the name is legal (vm.old is a VM
      # name); a component bound at Windows' own 255.
      return nil unless name.match?(%r{\A[^\\/:*?"<>|\x00-\x1f](?:[^\\/:*?"<>|\x00-\x1f]| )*[^\\/:*?"<>|\x00-\x1f]?\z})
      return nil if name.include?('..') || name.match?(/[. ]\z/)
      return nil unless name.length <= 255
      return nil if path.split('\\').any? { |segment| segment == '..' }
      return nil if path.split('\\').any? { |segment| segment.match?(/~\d+\z/) }

      folder_name = path.split('\\').last.to_s
      return nil unless folder_name.casecmp(name).zero?

      parent = normalize_windows_path(path.split('\\')[0..-2]&.join('\\'))
      return nil if parent.empty?

      roots = storage_roots
      return nil if roots.empty?

      roots.any? { |root| parent.casecmp(root).zero? } ? path : nil
    end

    # The wire half, one script, one round trip: exists, attributes, contents
    # in a single answer. The path riding the script is one the string rule
    # already attributed (its components matched a hypervisor-named root and a
    # clean machine name) — the escaping is belt, the string rule is braces,
    # and the belt is fog's single PsQuote owner:
    # the name rule allows the four typographic single quotes, and the PowerShell
    # tokenizer ends a single-quoted literal at all five quote characters, so
    # a doubling of only the ASCII apostrophe let a legal name close its own
    # literal. Any read that cannot be had (fog error, unparsable answer) keeps
    # the folder: the pre-flight licenses the delete, and no answer licenses
    # nothing.
    # @return [Symbol] :ok, :absent, or :keep (with the reason logged)
    def folder_preflight(vm, folder)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(folder)
      script = format(FOLDER_PREFLIGHT_SCRIPT, folder: quoted)
      out = vm.service.run_cmd(script, _skip_json: true)
      answer = out.stdout.to_s.strip
      case answer
      when 'ABSENT' then :absent
      when 'KEEP:JUNCTION' then keep_folder(folder, 'it is a reparse point (junction or symlink)')
      when 'KEEP:NESTED-JUNCTION'
        keep_folder(folder, 'a reparse point lives inside it, and Remove-Item -Recurse on Windows ' \
                            'PowerShell 5.1 deletes through child junctions into the target')
      when 'KEEP:HIDDEN' then keep_folder(folder, 'it is hidden')
      when /\AFORBIDDEN:/ then keep_folder(folder, 'the remote refused the path itself')
      when /\ANAMES:/ then folder_contents_ok?(vm, folder, answer.delete_prefix('NAMES:'))
      else keep_folder(folder, 'the pre-flight answer was not the shape this rule understands')
      end
    rescue StandardError => e
      logger.warn "The config-folder pre-flight for #{folder} did not answer (#{e.class}); the folder stays"
      :keep
    end

    # The chain question of the destroy pre-flight: does this machine
    # carry checkpoints — or can the read not be asked at all? Only :absent
    # licenses the destroy; :present says why, and :unknown (no service to
    # ask, a raising read, an answer that is not a verdict word) refuses
    # because a chain that cannot be seen cannot be proven absent. The read
    # rides the machine's own node-scoped service where it has one and the
    # resource's client otherwise — the same routing the role removal runs on.
    # @return [Symbol] :absent, :present, or :unknown
    def checkpoint_verdict(vm)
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

    def keep_folder(folder, reason)
      logger.info "The config folder #{folder} stays: #{reason}"
      :keep
    end

    # The content attribution, measured against the layout the hypervisor
    # actually writes: the config lives ONE LEVEL DOWN in `Virtual Machines\`
    # and is named for the machine's GUID (`{id}.vmcx`, `{id}.vmrs`), not for
    # its name — so attribution runs on the id (the machine name second, for
    # any layout that spells it), and the read is recursive. A second
    # machine's config in this folder is the collision the rule exists for —
    # recursing would delete both. Snapshots, avhdx files and the snapshot
    # directories carry no config signature and pass with the folder.
    def folder_contents_ok?(vm, folder, names_blob)
      names = names_blob.split(';').map(&:strip).reject(&:empty?).map(&:downcase)
      configs = names.select { |n| n.end_with?('.vmcx', '.vmrs') }
      attributed = [vm.id.to_s.downcase, vm.name.to_s.downcase]
      foreign = configs.reject { |n| attributed.include?(n.sub(/\.(vmcx|vmrs)\z/, '')) }
      return keep_folder(folder, 'another machine’s config file lives in it') unless foreign.empty?

      unless configs.any? { |n| n.end_with?('.vmcx') && attributed.include?(n.delete_suffix('.vmcx')) }
        return keep_folder(folder, 'this folder holds no config file of this machine')
      end

      :ok
    end

    # A create rollback's folder verdict (see the rollback in create_vm): the
    # machine's own folder per the two-root rule and its pre-flight, kept if
    # any disk file still lives inside it — the rollback detached every drive
    # without deciding any file, so an attached pre-existing disk inside the
    # folder is a survivor by definition, and the recursing folder delete
    # would take it without being asked to.
    def rollback_folder_delete?(vm)
      machine_folder = folder_deletion_path(vm)
      return false unless machine_folder
      return false unless folder_preflight(vm, machine_folder) == :ok

      survivor = vm.hard_drives.any? { |hdd| file_lives_in?(hdd, machine_folder) }
      if survivor
        logger.warn "The config folder of #{vm.name} keeps itself: a disk file still lives in it, " \
                    'and the rollback detached rather than decided it'
        false
      else
        true
      end
    end

    # "SOMEWHERE INSIDE the machine folder" counts — the direct
    # child or any level deeper. Hyper-V's own default layout puts the disks
    # one level down ("<folder>\Virtual Hard Disks\"), and the folder delete
    # RECURSES: a file this destroy refused to delete at ANY depth inside the
    # folder must keep the folder, or Remove-Item -Recurse takes exactly the
    # disk — including a shared, reserved one — that the survivor rule just
    # refused. A same-spelling-prefix that is not under the folder (a sibling
    # "lab-vm2-backup") does NOT count: containment is by path level.
    def file_lives_in?(hdd, folder)
      # Normalize BEFORE splitting: drive_deletion_allowed? (the neighbor that
      # just refused this file) reads slash paths as the same path, so
      # containment must not see a "C:/…" disk as one element — the pre-fix
      # raw split made a slash-path refused disk "outside" and the recursion
      # took it (measured before the fix).
      full = normalize_windows_path(hdd.path)
      parent = normalize_windows_path(full.split('\\')[0..-2]&.join('\\'))
      folder = normalize_windows_path(folder.to_s)
      return false if parent.empty? || folder.empty?

      parent.casecmp(folder).zero? || parent.downcase.start_with?("#{folder.downcase}\\")
    end

    # --- the drive rule (call-site path check) ------------------------------------

    # A disk file is deleted (not just detached) only when its path is
    # attributable to this machine the same way the folder is. Attribution
    # answers to four layouts, and nothing else:
    #
    #   * parent IS the attributed machine folder — the one layout the config
    #     and its disks share when the hypervisor puts them together;
    #   * parent is INSIDE the attributed machine folder at any depth — the
    #     default `Virtual Hard Disks\` subfolder lives here, and a folder
    #     delete that recursed was already taking these files anyway;
    #   * parent is directly one of the roots the hypervisor named;
    #   * parent is a folder NAMED FOR THE MACHINE directly under such a
    #     root — the stand-alone default `<virtual_hard_disk_path>\<name>\`,
    #     which is neither the config folder nor a root child, and whose
    #     refused disks were the orphans this rule exists to prevent.
    #
    # No traversal or short-name segment anywhere, in any arm. The fog model's
    # own sharing check rides the delete itself (destroy(underlying: true)
    # refuses a drive whose persistent-reservations state is not proven absent
    # — SharedDiskDeleteRefused), and this plugin reads that same property
    # before the wire so a destroy whose disk cannot be proven unshared
    # detaches and leaves the file rather than failing half-torn-down: an
    # orphaned file is recoverable, a wrongly deleted one is not.
    # @return [Boolean] delete the file with the detach
    def drive_deletion_allowed?(vm, hdd)
      path = normalize_windows_path(hdd.path)
      return false if path.empty?
      return false if path.split('\\').any? { |segment| segment == '..' || segment.match?(/~\d+\z/) }

      parent = normalize_windows_path(path.split('\\')[0..-2]&.join('\\'))
      machine_folder = folder_deletion_path(vm)
      roots = storage_roots
      return false if roots.empty?

      attributable = parent.casecmp(machine_folder.to_s).zero? ||
                     roots.any? { |root| parent.casecmp(root).zero? } ||
                     folder_holds?(machine_folder, parent) ||
                     machine_named_folder?(vm, parent, roots)
      return false unless attributable

      if hdd.respond_to?(:support_persistent_reservations) && hdd.support_persistent_reservations != false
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

    # A folder carrying the machine's own name, directly under one of the
    # roots the hypervisor named: the stand-alone default disk layout
    # (<hard-disk root>\<vm-name>\Disk.vhdx), whose disks are neither in the
    # config folder nor directly under a root — the shape whose refused
    # deletes were the orphans this rule exists to prevent.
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
