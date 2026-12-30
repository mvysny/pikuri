# frozen_string_literal: true

require 'fileutils'
require 'securerandom'

module Pikuri
  module Thunderbird
    # Locates the active Thunderbird profile on disk and derives the paths
    # the mail/calendar backends read. Discovery *never guesses*: it either
    # resolves one profile unambiguously, raises {DiscoveryError} with a
    # fix, or (when Thunderbird isn't installed) returns +nil+ so the
    # extension can simply omit the tools.
    #
    #   profile = Pikuri::Thunderbird::Profile.discover  # => Profile or nil
    #   profile&.gloda_path      # …/global-messages-db.sqlite
    #   profile&.gloda?          # is the Gloda index present?
    #   profile&.calendar_dir    # …/calendar-data
    #
    # Three roots are probed, in this order: **snap**
    # (+~/snap/thunderbird/common/.thunderbird+), **apt** (+~/.thunderbird+,
    # any distro's package) and **xdg** (+$XDG_CONFIG_HOME/thunderbird+,
    # +~/.config/thunderbird+ by default), where a recent Thunderbird puts its
    # profile unless +~/.thunderbird+ exists. Thunderbird's own Flatpak is out
    # of scope.
    #
    # A profile with no mail account (Thunderbird started once, its account
    # wizard closed) doesn't count. If *two* roots hold a profile with an account (a stale
    # apt profile left behind by an apt→snap migration is the common case),
    # discovery raises rather than guess which is live — the one-time fix
    # (delete the obsolete root) beats a liveness heuristic that guesses
    # wrong exactly there. An explicit +profile_dir:+ override bypasses all
    # of this. Discovery only reads, so a read-only profile is fine.
    #
    # == Implementation details
    #
    # Roots are compared by +File.realpath+: started while +~/.thunderbird+
    # existed and its own root didn't, the snap launcher links
    # +~/snap/thunderbird/common/.thunderbird -> ~/.thunderbird+, so both
    # roots are one directory and one profile, found as +:snap+.
    #
    # Within a root, the active profile is the one an +[Install<hash>]+
    # section of +profiles.ini+ names, a section per Thunderbird installation:
    #
    #   [Profile0]
    #   Path=1mvs582m.default-release
    #   [Install3DDF446CE6CB1A45]
    #   Default=1mvs582m.default-release     # in use
    #   [Profile1]
    #   Path=nucle2h5.default
    #   Default=1                            # never used, and empty
    #
    # When these sections name different profiles, the only one with a mail
    # account wins, else discovery raises. An ini without them (an older
    # Thunderbird's) falls back to +Default=1+, or to the sole profile when
    # there's exactly one and none is marked default. +Path+ is relative to
    # the ini's directory unless +IsRelative=0+.
    #
    # A mail account is a +mail.server.serverN.type+ in +prefs.js+ other
    # than +none+, which is Local Folders: every profile gets those on first
    # start, so a +Mail/+ directory proves nothing. Nor does a missing Gloda
    # index — a real profile has none until its first indexing finishes.
    class Profile
      LOGGER = Pikuri.logger_for('Thunderbird::Profile')

      # @return [String] the snap's root.
      SNAP_ROOT = File.expand_path('~/snap/thunderbird/common/.thunderbird')

      # @return [String] the root of a distro's package (deb, rpm).
      APT_ROOT = File.expand_path('~/.thunderbird')

      # @return [String] where a user finds the setting {#gloda_setting} reads,
      #   as Thunderbird 162 words it.
      INDEXING_SETTING = 'Settings → General → "Turn on search across all email accounts"'

      # @return [Array<String>] where an admin changes Thunderbird's defaults, in
      #   the order Fedora's build loads them, after the program's own.
      SYSTEM_PREF_DIRS = %w[/etc/thunderbird/pref /etc/thunderbird/defaults/pref].freeze

      # Raised when discovery is ambiguous or an override is unusable — the
      # message names the offending paths and the fix. Not recoverable by
      # the LLM; it's a wiring/config problem for the human.
      class DiscoveryError < StandardError; end

      # @return [String] absolute path of the resolved profile directory.
      attr_reader :dir

      # @return [Symbol] +:snap+, +:apt+, +:xdg+ or +:override+ — which root this
      #   came from. Drives {#outbox_dir} (snap confinement differs).
      attr_reader :variant

      # Discover the active profile, or return +nil+ when Thunderbird is not
      # installed (no +profiles.ini+ under any probed root).
      #
      # When every found profile lacks a mail account, the first root's wins,
      # so a fresh install is still found.
      #
      # @param profile_dir [String, nil] explicit override; when given, it is
      #   used verbatim (expanded) and the root scan is skipped.
      # @param roots [Hash{Symbol => String}] install roots to probe, in
      #   preference order; the spec points it at temp dirs.
      # @return [Profile, nil] the resolved profile, or +nil+ if none found.
      # @raise [DiscoveryError] if +profile_dir+ isn't a directory, if two
      #   roots hold a profile with a mail account, or if a root's
      #   +profiles.ini+ doesn't say which of its profiles is in use.
      def self.discover(profile_dir: nil, roots: default_roots)
        return from_override(profile_dir) if profile_dir

        present = roots.select { |_, root| File.file?(File.join(root, 'profiles.ini')) }
                       .uniq { |_, root| File.realpath(root) }
                       .map { |variant, root| new(dir: resolve_within(root), variant: variant) }
        return nil if present.empty?

        live = present.select(&:mail_account?)
        if live.size > 1
          paths = live.map(&:dir).join(' and ')
          raise DiscoveryError,
                "Found Thunderbird profiles with mail accounts under two roots (#{paths}). " \
                'This usually means a stale profile from an old install. Delete the ' \
                'obsolete root, or pass profile_dir: to pick one explicitly.'
        end

        live.first || present.first
      end

      # The install roots {.discover} probes, in preference order.
      #
      # @return [Hash{Symbol => String}] variant => absolute path.
      def self.default_roots
        config = ENV['XDG_CONFIG_HOME'].to_s
        # Thunderbird ignores a relative one too, as the XDG spec asks.
        config = File.expand_path('~/.config') unless config.start_with?('/')
        { snap: SNAP_ROOT, apt: APT_ROOT, xdg: File.join(config, 'thunderbird') }
      end

      # Every profile under every root, the unused ones too, for a log line that
      # shows whether the right one is in sight:
      #
      #   Profile.survey
      #   # => "/home/me/.thunderbird: no such folder; /home/me/.config/thunderbird: " \
      #   #    "nucle2h5.default (no mail index), 1mvs582m.default-release (mail index of 213.4 MB)"
      #
      # @param roots [Hash{Symbol => String}] see {.discover}.
      # @return [String]
      def self.survey(roots: default_roots)
        roots.values.map { |root| "#{root}: #{survey_root(root)}" }.join('; ')
      end

      # @param root [String]
      # @return [String]
      def self.survey_root(root)
        return 'no such folder' unless File.directory?(root)

        ini_path = File.join(root, 'profiles.ini')
        return 'no profiles.ini' unless File.file?(ini_path)

        profiles = parse_ini(File.read(ini_path)).select { |name, s| name.start_with?('Profile') && s['Path'] }.values
        return 'no profile in its profiles.ini' if profiles.empty?

        profiles.map { |s| "#{s['Path']} (#{new(dir: section_dir(s, ini_path), variant: :override).index_label})" }
                .join(', ')
      end
      private_class_method :survey_root

      # @param dir [String] resolved profile directory (absolute).
      # @param variant [Symbol] originating root (+:snap+/+:apt+/+:xdg+/+:override+).
      # @return [Profile]
      def initialize(dir:, variant:)
        @dir = dir
        @variant = variant
      end

      # @return [String] path to the Gloda full-text index DB.
      def gloda_path = File.join(@dir, 'global-messages-db.sqlite')

      # @return [Boolean] whether the Gloda index exists (the mail backend's
      #   +available?+ gate).
      def gloda? = File.file?(gloda_path)

      # @return [String] the Gloda index in a log line: +"mail index of 213.4 MB"+
      #   or +"no mail index"+.
      def index_label
        gloda? ? format('mail index of %.1f MB', File.size(gloda_path) / 1e6) : 'no mail index'
      end

      # Whether Thunderbird keeps the Gloda index current, which its
      # {INDEXING_SETTING} decides. Switched off, the indexer stops and the file
      # stays, frozen.
      #
      # +prefs.js+ names the setting only when it differs from the default, and
      # the default is the build's: on in Mozilla's, off in Fedora's. So a silent
      # +prefs.js+ means "as this Thunderbird came", and the answer is in the
      # program's own folder, which +compatibility.ini+ names:
      #
      #   LastPlatformDir=/usr/lib64/thunderbird
      #   # /usr/lib64/thunderbird/defaults/pref/all-redhat.js:
      #   pref("mailnews.database.global.indexer.enabled", false);
      #
      # An admin's {SYSTEM_PREF_DIRS} override that folder.
      #
      # @param system_pref_dirs [Array<String>] the spec points it at temp dirs.
      # @return [Symbol] +:on+, +:off+, or +:unknown+ when +prefs.js+ is silent
      #   and the default can't be read, as in a sandboxed host.
      def gloda_setting(system_pref_dirs: SYSTEM_PREF_DIRS)
        case indexer_pref([prefs_path]) || default_indexer_pref(system_pref_dirs)
        when 'true' then :on
        when 'false' then :off
        else :unknown
        end
      end

      # @return [Boolean] +false+ only when {#gloda_setting} is known to be off.
      def gloda_indexing? = gloda_setting != :off

      # @return [String] Thunderbird's preferences, which map each mail
      #   account to its store directory (see {MessageStore}).
      def prefs_path = File.join(@dir, 'prefs.js')

      # @return [Boolean] whether +prefs.js+ names an account beyond Local
      #   Folders; +false+ when there is no +prefs.js+.
      def mail_account?
        return false unless File.file?(prefs_path)

        File.foreach(prefs_path, encoding: 'UTF-8').any? do |line|
          line.match?(/\Auser_pref\("mail\.server\.server\d+\.type",\s*"(?!none")/)
        end
      end

      # @return [String] the calendar stores directory.
      def calendar_dir = File.join(@dir, 'calendar-data')

      # @return [String] cached network-calendar store (CalDAV etc.).
      def calendar_cache_db = File.join(calendar_dir, 'cache.sqlite')

      # @return [String] local ("storage") calendar store.
      def calendar_local_db = File.join(calendar_dir, 'local.sqlite')

      # @return [Array<String>] existing calendar DBs (cache first — it holds
      #   the CalDAV events; local holds storage calendars). Empty when the
      #   calendar-data dir has neither.
      def calendar_dbs
        [calendar_cache_db, calendar_local_db].select { |p| File.file?(p) }
      end

      # A directory a *snap-confined* Thunderbird can read a hand-off file
      # from. Snap's +home+ interface blocks hidden +$HOME+ dirs (so the
      # +~/.cache+ snapshot dir is unreadable by the confined app — see
      # +design/architecture.md+ § "Platform confinement"); we stage instead in
      # the variant's own readable root: the snap-owned data area for +:snap+
      # (readable regardless of the dotfile rule), the unconfined profile dir
      # for the others. {#stage} writes there.
      #
      # @return [String] +…/snap/thunderbird/common/pikuri-outbox+ or
      #   +<profile>/pikuri-outbox+.
      def outbox_dir
        base = @variant == :snap ? File.dirname(SNAP_ROOT) : @dir
        File.join(base, 'pikuri-outbox')
      end

      # Writes a hand-off file into {#outbox_dir}, reaped at process exit:
      #
      #   @launcher.launch(profile.stage(ics, 'ics'))  # …/pikuri-outbox/handoff-3f9c….ics
      #
      # Reap-at-exit, not immediately: Thunderbird reads the file when its
      # wizard or compose window opens, seconds after the hand-off, and the
      # human then takes their time while the session lives. A one-shot that
      # exits at once can out-race a *cold* Thunderbird start — best-effort,
      # as with the detached launch.
      #
      # @param content [String] the file's bytes.
      # @param ext [String] its extension, which tells Thunderbird what it is.
      # @return [String] the staged file's absolute path.
      def stage(content, ext)
        FileUtils.mkdir_p(outbox_dir, mode: 0o700)
        path = File.join(outbox_dir, "handoff-#{SecureRandom.hex(8)}.#{ext}")
        File.binwrite(path, content)
        Pikuri::Finalizers.register { FileUtils.rm_f(path) }
        path
      end

      # @param profile_dir [String]
      # @return [Profile]
      # @raise [DiscoveryError] if it isn't a directory.
      def self.from_override(profile_dir)
        dir = File.expand_path(profile_dir)
        unless File.directory?(dir)
          raise DiscoveryError, "profile_dir #{dir.inspect} is not a directory."
        end

        new(dir: dir, variant: :override)
      end
      private_class_method :from_override

      # @param root [String] an install root known to hold a profiles.ini.
      # @return [String] the resolved (absolute) profile directory.
      # @raise [DiscoveryError] on an unresolvable / ambiguous ini.
      def self.resolve_within(root)
        ini_path = File.join(root, 'profiles.ini')
        sections = parse_ini(File.read(ini_path))
        profiles = sections.select { |name, _| name.start_with?('Profile') }.values
        raise DiscoveryError, "#{ini_path}: no [Profile…] sections." if profiles.empty?

        installs = sections.select { |name, _| name.start_with?('Install') }.values
        in_use = installs.filter_map { |s| s['Default'] }.uniq
        section = in_use.empty? ? default_section(profiles, ini_path) : install_section(profiles, in_use, ini_path)
        section_dir(section, ini_path)
      end
      private_class_method :resolve_within

      # Pick the profile the +[Install…]+ sections name.
      #
      # @param profiles [Array<Hash{String => String}>] the +[ProfileN]+ sections.
      # @param in_use [Array<String>] the distinct +Default=+ values of the
      #   +[Install…]+ sections, each written as its profile's +Path=+.
      # @param ini_path [String] resolves the paths, and for error messages.
      # @return [Hash{String => String}] the chosen +[ProfileN]+ section.
      # @raise [DiscoveryError] when they name no listed profile, or several of
      #   which not exactly one has a mail account.
      def self.install_section(profiles, in_use, ini_path)
        named = profiles.select { |s| in_use.include?(s['Path']) }
        if named.empty?
          raise DiscoveryError,
                "#{ini_path}: its [Install…] sections name #{in_use.join(', ')}, which no [Profile…] section " \
                'lists. Pass profile_dir: to pick a profile.'
        end
        return named.first if named.size == 1

        live = named.select { |s| new(dir: section_dir(s, ini_path), variant: :override).mail_account? }
        return live.first if live.size == 1

        raise DiscoveryError,
              "#{ini_path}: its [Install…] sections name several profiles (#{labels(named)}), and " \
              "#{live.empty? ? 'none' : 'more than one'} has a mail account. Pass profile_dir: to pick one."
      end
      private_class_method :install_section

      # Pick the active profile when no +[Install…]+ section names one.
      #
      # @param profiles [Array<Hash{String => String}>] the +[ProfileN]+ sections.
      # @param ini_path [String] for error messages.
      # @return [Hash{String => String}] the chosen +[ProfileN]+ section.
      # @raise [DiscoveryError] on several profiles with no default.
      def self.default_section(profiles, ini_path)
        default = profiles.find { |s| s['Default'] == '1' }
        return default if default
        return profiles.first if profiles.size == 1

        raise DiscoveryError,
              "#{ini_path}: several profiles (#{labels(profiles)}) and none is Default=1. " \
              'Pass profile_dir: to pick one.'
      end
      private_class_method :default_section

      # @param section [Hash{String => String}] a +[ProfileN]+ section.
      # @param ini_path [String] the ini a relative +Path+ is resolved beside.
      # @return [String] the profile's absolute directory.
      # @raise [DiscoveryError] when the section has no +Path=+.
      def self.section_dir(section, ini_path)
        path = section['Path'] or
          raise DiscoveryError, "#{ini_path}: chosen profile has no Path= key."

        # IsRelative defaults to relative; only an explicit 0 means absolute.
        section['IsRelative'] == '0' ? File.expand_path(path) : File.join(File.dirname(ini_path), path)
      end
      private_class_method :section_dir

      # @param profiles [Array<Hash{String => String}>]
      # @return [String] their names, for an error message.
      def self.labels(profiles) = profiles.map { |s| s['Name'] || s['Path'] }.join(', ')
      private_class_method :labels

      # Minimal INI parse: +[Section]+ headers + +key=value+ lines. Blank
      # lines and +;+/+#+ comments ignored; values keep their case.
      #
      # @param text [String]
      # @return [Hash{String => Hash{String => String}}]
      def self.parse_ini(text)
        sections = {}
        current = nil
        text.each_line do |line|
          line = line.strip
          next if line.empty? || line.start_with?(';', '#')

          if (m = line.match(/\A\[(.+)\]\z/))
            current = (sections[m[1]] ||= {})
          elsif current && (m = line.match(/\A([^=]+)=(.*)\z/))
            current[m[1].strip] = m[2].strip
          end
        end
        sections
      end
      private_class_method :parse_ini

      private

      # @param system_pref_dirs [Array<String>]
      # @return [String, nil] +"true"+ or +"false"+, the setting's default in the
      #   Thunderbird that last ran this profile; +nil+ when its files can't be
      #   read. A build that doesn't name it there has Mozilla's own, on.
      def default_indexer_pref(system_pref_dirs)
        ini_path = File.join(@dir, 'compatibility.ini')
        return unless File.file?(ini_path)

        # Bytes, as a path needn't be valid UTF-8.
        program_dir = File.binread(ini_path)[/^LastPlatformDir=(.+)$/, 1] or return
        defaults = File.join(program_dir, 'defaults', 'pref')
        return unless File.directory?(defaults)

        indexer_pref([defaults, *system_pref_dirs].flat_map { |dir| pref_files(dir) }) || 'true'
      rescue SystemCallError => e
        LOGGER.warn("can't read Thunderbird's default preferences: #{e.message}")
        nil
      end

      # @param dir [String]
      # @return [Array<String>] its preference files in the order Thunderbird
      #   loads them, reverse alphabetical; empty when there is no such folder.
      # @raise [SystemCallError] when the folder can't be read.
      def pref_files(dir)
        return [] unless File.directory?(dir)

        Dir.children(dir).select { |name| name.end_with?('.js') }.sort.reverse.map { |name| File.join(dir, name.b) }
      end

      # @param paths [Array<String>] preference files; one that isn't there is skipped.
      # @return [String, nil] +"true"+ or +"false"+, the last value they give the
      #   indexer's setting; +nil+ when none does.
      def indexer_pref(paths)
        paths.select { |path| File.file?(path) }.flat_map do |path|
          File.binread(path).scan(/^\s*(?:user_)?pref\("mailnews\.database\.global\.indexer\.enabled",\s*(true|false)/)
        end.flatten.last
      end
    end
  end
end
