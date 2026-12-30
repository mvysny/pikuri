# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'

describe Pikuri::Thunderbird::Profile do
  Profile = Pikuri::Thunderbird::Profile

  describe '.discover with explicit profile_dir' do
    it 'uses the override verbatim and derives paths' do
      Dir.mktmpdir do |dir|
        profile = Profile.discover(profile_dir: dir)
        assert_equal dir, profile.dir
        assert_equal :override, profile.variant
        assert_equal File.join(dir, 'global-messages-db.sqlite'), profile.gloda_path
        assert_equal File.join(dir, 'calendar-data'), profile.calendar_dir
      end
    end

    it 'raises when the override is not a directory' do
      assert_raises(Profile::DiscoveryError) do
        Profile.discover(profile_dir: '/no/such/dir/here')
      end
    end
  end

  describe '.discover across install roots' do
    around do |example|
      Dir.mktmpdir do |home|
        @home = home
        example.run
      end
    end

    def roots = %i[snap apt xdg].to_h { |variant| [variant, File.join(@home, variant.to_s)] }

    # A root holding one Default=1 profile; +account_type:+ nil writes no prefs.js.
    def make_root(root, account_type: 'imap')
      FileUtils.mkdir_p(File.join(root, 'p.default'))
      File.write(File.join(root, 'profiles.ini'), "[Profile0]\nPath=p.default\nIsRelative=1\nDefault=1\n")
      return unless account_type

      File.write(File.join(root, 'p.default', 'prefs.js'), <<~JS)
        user_pref("mail.server.server1.type", "none");
        user_pref("mail.server.server2.type", "#{account_type}");
      JS
    end

    it 'returns nil when no root holds a profiles.ini' do
      assert_nil Profile.discover(roots: roots)
    end

    it 'finds the one root that holds a profile' do
      make_root(roots[:apt])
      profile = Profile.discover(roots: roots)
      assert_equal File.join(roots[:apt], 'p.default'), profile.dir
      assert_equal :apt, profile.variant
    end

    it 'finds a profile in the xdg root, passing over a ~/.thunderbird without one' do
      FileUtils.mkdir_p(roots[:apt])
      make_root(roots[:xdg])
      assert_equal :xdg, Profile.discover(roots: roots).variant
    end

    it 'raises when ~/.thunderbird and the xdg root both hold a mail account' do
      make_root(roots[:apt])
      make_root(roots[:xdg])
      error = assert_raises(Profile::DiscoveryError) { Profile.discover(roots: roots) }
      assert_includes error.message, roots[:xdg]
    end

    it 'reads a read-only root, writing nothing' do
      make_root(roots[:xdg])
      before = Dir.glob('**/*', File::FNM_DOTMATCH, base: @home)
      dirs = [roots[:xdg], File.join(roots[:xdg], 'p.default')]
      FileUtils.chmod(0o500, dirs)
      assert_equal :xdg, Profile.discover(roots: roots).variant
      assert_equal before, Dir.glob('**/*', File::FNM_DOTMATCH, base: @home)
    ensure
      FileUtils.chmod(0o700, dirs) if dirs
    end

    it 'treats a snap root symlinked to the apt root as one profile' do
      make_root(roots[:apt])
      File.symlink(roots[:apt], roots[:snap])
      profile = Profile.discover(roots: roots)
      assert_equal :snap, profile.variant
      assert profile.mail_account?
    end

    it 'skips a profile with no mail account' do
      make_root(roots[:snap], account_type: 'none')
      make_root(roots[:apt])
      assert_equal :apt, Profile.discover(roots: roots).variant
    end

    it 'picks the first root when no profile has a mail account' do
      make_root(roots[:snap], account_type: nil)
      make_root(roots[:apt], account_type: 'none')
      assert_equal :snap, Profile.discover(roots: roots).variant
    end

    it 'raises when two roots hold a profile with a mail account' do
      make_root(roots[:snap])
      make_root(roots[:apt], account_type: 'pop3')
      error = assert_raises(Profile::DiscoveryError) { Profile.discover(roots: roots) }
      assert_includes error.message, roots[:apt]
    end
  end

  it '.survey names every profile under every root with its index, and what a root lacks' do
    Dir.mktmpdir do |home|
      roots = %i[snap apt xdg].to_h { |variant| [variant, File.join(home, variant.to_s)] }
      FileUtils.mkdir_p([roots[:apt], File.join(roots[:xdg], 'b.default-release')])
      File.write(File.join(roots[:xdg], 'profiles.ini'),
                 "[Profile1]\nPath=a.default\n[InstallX]\nDefault=b.default-release\n[Profile0]\nPath=b.default-release\n")
      File.write(File.join(roots[:xdg], 'b.default-release', 'global-messages-db.sqlite'), 'x' * 1_200_000)

      assert_equal "#{roots[:snap]}: no such folder; #{roots[:apt]}: no profiles.ini; #{roots[:xdg]}: " \
                   'a.default (no mail index), b.default-release (mail index of 1.2 MB)',
                   Profile.survey(roots: roots)
    end
  end

  describe '.default_roots' do
    around do |example|
      saved = ENV['XDG_CONFIG_HOME']
      example.run
    ensure
      ENV['XDG_CONFIG_HOME'] = saved
    end

    def xdg_root(config_home)
      ENV['XDG_CONFIG_HOME'] = config_home
      Profile.default_roots.fetch(:xdg)
    end

    it 'follows XDG_CONFIG_HOME' do
      assert_equal '/elsewhere/config/thunderbird', xdg_root('/elsewhere/config')
    end

    it 'takes ~/.config when XDG_CONFIG_HOME is unset, empty or relative' do
      [nil, '', 'config'].each do |value|
        assert_equal File.expand_path('~/.config/thunderbird'), xdg_root(value)
      end
    end

    it 'probes ~/.thunderbird before the xdg root, as Thunderbird does' do
      assert_equal %i[snap apt xdg], Profile.default_roots.keys
    end
  end

  describe 'derived presence probes' do
    it 'reports gloda? and calendar_dbs from disk' do
      Dir.mktmpdir do |dir|
        profile = Profile.discover(profile_dir: dir)
        refute profile.gloda?, 'no Gloda file yet'
        assert_empty profile.calendar_dbs

        File.write(profile.gloda_path, '')
        FileUtils.mkdir_p(profile.calendar_dir)
        File.write(profile.calendar_cache_db, '')

        assert profile.gloda?
        assert_equal [profile.calendar_cache_db], profile.calendar_dbs
      end
    end

    describe '#gloda_setting' do
      # A profile last run by a Thunderbird whose folder holds +defaults+, file
      # name => text, as Fedora's all-redhat.js is.
      def with_profile(defaults: {}, prefs: nil)
        Dir.mktmpdir do |home|
          pref_dir = File.join(home, 'program', 'defaults', 'pref')
          FileUtils.mkdir_p([pref_dir, File.join(home, 'profile')])
          defaults.each { |name, text| File.write(File.join(pref_dir, name), text) }
          profile = Profile.discover(profile_dir: File.join(home, 'profile'))
          File.write(profile.prefs_path, prefs) if prefs
          File.write(File.join(profile.dir, 'compatibility.ini'),
                     "[Compatibility]\nLastVersion=162.0\nLastPlatformDir=#{home}/program\nLastAppDir=#{home}/program\n")
          yield profile, home
        end
      end

      def pref(value, name = 'pref') = %(#{name}("mailnews.database.global.indexer.enabled", #{value});\n)

      it 'takes what prefs.js says over the default' do
        with_profile(defaults: { 'all-redhat.js' => pref(false) }, prefs: pref(true, 'user_pref')) do |profile|
          assert_equal :on, profile.gloda_setting
        end
        with_profile(prefs: pref(false, 'user_pref')) do |profile|
          assert_equal :off, profile.gloda_setting
          refute profile.gloda_indexing?
        end
      end

      it "takes the program's default when prefs.js is silent or missing: off in Fedora's" do
        silent = %(user_pref("mail.server.server1.type", "imap");\n)
        [silent, nil].each do |prefs|
          with_profile(defaults: { 'all-redhat.js' => "/* off */\n#{pref(false)}", 'channel-prefs.js' => '' },
                       prefs:) do |profile|
            assert_equal :off, profile.gloda_setting
            refute profile.gloda_indexing?
          end
        end
      end

      it 'takes the alphabetically first of two files that disagree, as Thunderbird loads it last' do
        with_profile(defaults: { 'all-redhat.js' => pref(false), 'vendor.js' => pref(true) }) do |profile|
          assert_equal :off, profile.gloda_setting
        end
        with_profile(defaults: { 'all-redhat.js' => pref(true), 'vendor.js' => pref(false) }) do |profile|
          assert_equal :on, profile.gloda_setting
        end
      end

      it "is on when the program doesn't name it, as in Mozilla's build" do
        with_profile(defaults: { 'channel-prefs.js' => "// #{pref(false)}" }) do |profile|
          assert_equal :on, profile.gloda_setting
        end
      end

      it "lets the system's folders override the program's, the later one winning" do
        with_profile(defaults: { 'all-redhat.js' => pref(false) }) do |profile, home|
          dirs = %w[pref defaults/pref].map { |name| File.join(home, 'etc', name) }
          assert_equal :off, profile.gloda_setting(system_pref_dirs: dirs), 'no such folders'
          FileUtils.mkdir_p(dirs)
          File.write(File.join(dirs[0], 'local.js'), pref(true))
          assert_equal :on, profile.gloda_setting(system_pref_dirs: dirs)
          File.write(File.join(dirs[1], 'local.js'), pref(false))
          assert_equal :off, profile.gloda_setting(system_pref_dirs: dirs)
        end
      end

      it "is unknown, with a warning, when a default file can't be read" do
        skip 'root reads any file' if Process.uid.zero?

        with_profile(defaults: { 'local.js' => pref(false) }) do |profile, home|
          File.chmod(0, File.join(home, 'program', 'defaults', 'pref', 'local.js'))
          previous = Pikuri.log_io
          Pikuri.log_io = StringIO.new
          assert_equal :unknown, profile.gloda_setting
          assert_match(/WARN.*can't read Thunderbird's default preferences: Permission denied/, Pikuri.log_io.string)
        ensure
          Pikuri.log_io = previous
        end
      end

      it "follows a program folder whose name isn't valid UTF-8" do
        with_profile(defaults: { 'all-redhat.js' => pref(false) }) do |profile, home|
          program = "#{home}/caf".b + "\xE9".b
          File.rename(File.join(home, 'program'), program)
          File.binwrite(File.join(profile.dir, 'compatibility.ini'), "LastPlatformDir=".b + program + "\n")
          assert_equal :off, profile.gloda_setting
        end
      end

      it "is unknown, and so not off, when the program's folder is out of reach" do
        with_profile do |profile, home|
          FileUtils.rm_r(File.join(home, 'program'))
          assert_equal :unknown, profile.gloda_setting
          assert profile.gloda_indexing?
          FileUtils.rm(File.join(profile.dir, 'compatibility.ini'))
          assert_equal :unknown, profile.gloda_setting
        end
      end
    end
  end

  describe '#outbox_dir' do
    it 'stages under the profile dir for an override (unconfined)' do
      Dir.mktmpdir do |dir|
        profile = Profile.discover(profile_dir: dir)
        assert_equal File.join(dir, 'pikuri-outbox'), profile.outbox_dir
      end
    end

    it 'stages under the profile dir for an xdg profile (unconfined)' do
      profile = Profile.new(dir: '/home/x/.config/thunderbird/p', variant: :xdg)
      assert_equal '/home/x/.config/thunderbird/p/pikuri-outbox', profile.outbox_dir
    end

    it 'stages in the snap-owned data area for a snap profile (dotfile-safe)' do
      profile = Profile.new(dir: '/home/x/snap/thunderbird/common/.thunderbird/p', variant: :snap)
      # The snap `home` interface can't read hidden ~/.cache, but the snap's own
      # common area is always readable — so we stage one level up from SNAP_ROOT.
      assert_equal File.join(File.dirname(Profile::SNAP_ROOT), 'pikuri-outbox'), profile.outbox_dir
    end
  end

  describe 'profiles.ini resolution' do
    def write_ini(root, body)
      File.write(File.join(root, 'profiles.ini'), body)
    end

    it 'resolves the Default=1 relative profile' do
      Dir.mktmpdir do |root|
        write_ini(root, <<~INI)
          [Profile0]
          Name=default
          IsRelative=1
          Path=ql3rk8ye.default
          Default=1

          [General]
          StartWithLastProfile=1
        INI
        resolved = Profile.send(:resolve_within, root)
        assert_equal File.join(root, 'ql3rk8ye.default'), resolved
      end
    end

    it 'uses the sole profile when none is marked default' do
      Dir.mktmpdir do |root|
        write_ini(root, "[Profile0]\nPath=only.default\nIsRelative=1\n")
        assert_equal File.join(root, 'only.default'), Profile.send(:resolve_within, root)
      end
    end

    it 'raises on several profiles with no Default=1' do
      Dir.mktmpdir do |root|
        write_ini(root, <<~INI)
          [Profile0]
          Name=one
          Path=one.default
          [Profile1]
          Name=two
          Path=two.default
        INI
        assert_raises(Profile::DiscoveryError) { Profile.send(:resolve_within, root) }
      end
    end

    it 'honors IsRelative=0 as an absolute path' do
      Dir.mktmpdir do |root|
        write_ini(root, "[Profile0]\nPath=/abs/profile\nIsRelative=0\nDefault=1\n")
        assert_equal '/abs/profile', Profile.send(:resolve_within, root)
      end
    end

    it 'prefers the profile [Install…] names over the empty Default=1 one' do
      Dir.mktmpdir do |root|
        # Verbatim from Fedora's Thunderbird 162.0 after a first start.
        write_ini(root, <<~INI)
          [General]
          StartWithLastProfile=1
          Version=2

          [Profile0]
          Name=default-release
          IsRelative=1
          Path=1mvs582m.default-release

          [Install3DDF446CE6CB1A45]
          Default=1mvs582m.default-release
          Locked=1

          [Profile1]
          Name=default
          IsRelative=1
          Path=nucle2h5.default
          Default=1
        INI
        assert_equal File.join(root, '1mvs582m.default-release'), Profile.send(:resolve_within, root)
      end
    end

    it 'matches an absolute profile that [Install…] names' do
      Dir.mktmpdir do |root|
        write_ini(root, "[InstallA]\nDefault=/abs/used\n[Profile0]\nPath=/abs/used\nIsRelative=0\n" \
                        "[Profile1]\nPath=other\nDefault=1\n")
        assert_equal '/abs/used', Profile.send(:resolve_within, root)
      end
    end

    it 'raises when [Install…] names a profile that is not listed' do
      Dir.mktmpdir do |root|
        write_ini(root, "[InstallA]\nDefault=gone\n[Profile0]\nPath=other\nDefault=1\n")
        error = assert_raises(Profile::DiscoveryError) { Profile.send(:resolve_within, root) }
        assert_includes error.message, 'gone'
      end
    end

    describe 'with several [Install…] sections' do
      around do |example|
        Dir.mktmpdir do |root|
          @root = root
          example.run
        end
      end

      # Profiles one, two and an unused Default=1; +installs+ names the one each
      # installation uses, +accounts+ those with a mail account.
      def resolve(installs:, accounts:)
        write_ini(@root, installs.each_with_index.map { |path, i| "[Install#{i}]\nDefault=#{path}\n" }.join + <<~INI)
          [Profile0]
          Path=one
          [Profile1]
          Path=two
          [Profile2]
          Path=unused
          Default=1
        INI
        accounts.each do |path|
          FileUtils.mkdir_p(File.join(@root, path))
          File.write(File.join(@root, path, 'prefs.js'), %(user_pref("mail.server.server2.type", "imap");\n))
        end
        Profile.send(:resolve_within, @root)
      end

      it 'takes the profile they agree on' do
        assert_equal File.join(@root, 'two'), resolve(installs: %w[two two], accounts: [])
      end

      it 'takes the only one of theirs with a mail account' do
        assert_equal File.join(@root, 'two'), resolve(installs: %w[one two], accounts: %w[two unused])
      end

      it 'raises when several of theirs have a mail account' do
        error = assert_raises(Profile::DiscoveryError) { resolve(installs: %w[one two], accounts: %w[one two]) }
        assert_includes error.message, 'one, two'
      end

      it 'raises when none of theirs has a mail account' do
        assert_raises(Profile::DiscoveryError) { resolve(installs: %w[one two], accounts: %w[unused]) }
      end
    end
  end
end
