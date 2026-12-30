# frozen_string_literal: true

require 'rspec/core'
require 'minitest'
require 'minitest/assertions'

require 'pikuri-thunderbird'
require 'fileutils'
require 'tmpdir'

# Silence Pikuri's default $stderr logging for the suite.
Pikuri.log_io = File.open(File::NULL, 'w')

# AGENTS.md "Tests" convention: rspec-core describe/it groups, minitest
# assertions. Mix the assertion module in + provide the `assertions`
# accessor the assert_* helpers need internally.
RSpec.configure do |config|
  config.include Minitest::Assertions
  config.include(Module.new do
    attr_writer :assertions

    def assertions
      @assertions ||= 0
    end

    # Yields a made-up Thunderbird profile, to put mail and events in, and the
    # real reader over it.
    def with_reader
      Dir.mktmpdir do |dir|
        fake = ThunderbirdDesktop::Testing::FakeProfile.new(File.join(dir, 'profile'))
        reader = ThunderbirdDesktop.open(profile: fake.profile, cache_dir: File.join(dir, 'cache'))
        yield fake, reader
      ensure
        reader&.close
      end
    end

    # @return [String] what pikuri logged during the block
    def logged
      previous = Pikuri.log_io
      Pikuri.log_io = StringIO.new
      yield
      Pikuri.log_io.string
    ensure
      Pikuri.log_io = previous
    end

    # Drafts over a profile in +dir+ that find no Thunderbird to start.
    def drafts_without_thunderbird(dir)
      ThunderbirdDesktop::Drafts.new(profile: ThunderbirdDesktop::Testing::FakeProfile.new(dir).profile,
                                     outbox: 'pikuri-outbox',
                                     launcher: ThunderbirdDesktop::Launcher.new(thunderbird_bin: 'no-such-program'))
    end

    # Minitest::Assertions#skip shadows rspec's own and raises an
    # exception rspec reports as a *failure* — so an environment guard
    # (`skip 'git not on PATH'`) reddens the build on precisely the
    # hosts it means to excuse. Delegate back to rspec's pending
    # machinery; the trailing backtrace arg is minitest's signature.
    def skip(message = nil, _backtrace = nil)
      RSpec::Core::Pending.instance_method(:skip).bind_call(self, message)
    end
  end)
end
