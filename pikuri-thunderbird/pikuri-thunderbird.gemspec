# frozen_string_literal: true

require_relative '../pikuri-core/lib/pikuri/version'

Gem::Specification.new do |spec|
  spec.name        = 'pikuri-thunderbird'
  spec.version     = Pikuri::VERSION
  spec.authors     = ['Martin Vysny']
  spec.email       = ['martin@vysny.me']

  spec.summary     = 'Local Thunderbird mail + calendar tools for pikuri.'
  spec.description = <<~DESC
    pikuri-thunderbird lets a pikuri agent search and read the user's
    *local* Thunderbird data — mail folders and cached calendars — by
    reading Thunderbird's own on-disk profile. It never speaks
    IMAP/POP3/SMTP itself and never egresses: search and read are both
    inbound-only, so the demo (+bin/pikuri-thunderbird+) breaks the
    lethal trifecta by construction, exactly like +pikuri-briefing --with-mail+.

    Mail search rides Thunderbird's Gloda index
    (+global-messages-db.sqlite+) as a pre-decoded corpus: pikuri copies a
    consistent snapshot, builds its own ephemeral FTS5 index over the
    decoded columns, and serves ranked search + full-body reads with no
    MIME parsing. Calendar reads come from the +calendar-data/*.sqlite+
    stores (normalized columns, no ICS parser for the common case).

    Any *outbound* action (compose a mail, create an event) is opt-in and
    always a human-gated hand-off to Thunderbird's own UI —
    pikuri writes nothing to Thunderbird's stores and sends nothing itself.
    See +pikuri-thunderbird/design/architecture.md+.
  DESC

  spec.homepage = 'https://github.com/mvysny/pikuri'
  spec.license  = 'MIT'

  spec.required_ruby_version = '>= 3.3'

  spec.metadata = {
    'source_code_uri'       => "#{spec.homepage}/tree/master",
    'changelog_uri'         => "#{spec.homepage}/blob/master/CHANGELOG.md",
    'bug_tracker_uri'       => "#{spec.homepage}/issues",
    'rubygems_mfa_required' => 'true'
  }

  spec.files = Dir[
    'lib/**/*.rb',
    'prompts/*.txt',
    'LICENSE',
    'README.md',
    'design/architecture.md'
  ]
  spec.require_paths = ['lib']

  # Agent runtime + Tool base class + Extension protocol + the Extractor
  # registry + Finalizers (snapshot reaping). Lockstep-versioned.
  spec.add_dependency 'pikuri-core', "= #{Pikuri::VERSION}"

  # Everything that knows Thunderbird: its profile, search index, mail and
  # calendar stores, and how to open a draft in it. Versioned on its own.
  spec.add_dependency 'thunderbird_desktop', '~> 0.1'

  # Parse-only: a stored message, down to one attachment part, and the headers
  # a reply answers. `require 'mail'` loads Net::SMTP, but nothing here calls
  # Mail#deliver or delivery_method.
  spec.add_dependency 'mail', '~> 2.9'

  # Shows an event on its own zone's clock beside the machine's.
  spec.add_dependency 'tzinfo', '~> 2.0'
end
