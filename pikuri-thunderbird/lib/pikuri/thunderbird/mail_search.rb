# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # The +thunderbird_mail_search+ tool — ranked, deduped search over the
    # local Thunderbird mailbox via {ThunderbirdDesktop::Gloda}. Inbound-only (no egress). Its
    # capability pair is +thunderbird_mail_read+, which fetches a hit's full
    # body by the +id:+ handle this tool returns (parent-document retrieval,
    # like corpus search→read).
    #
    # Sharing: +P_shared_locked+ — no state of its own, and the {ThunderbirdDesktop::Gloda}
    # backend it queries locks; see that class's +== Sharing+.
    class MailSearch < Pikuri::Tool
      LOGGER = Pikuri.logger_for('Thunderbird::MailSearch')

      # @return [Integer] default / max hits returned. The cap protects the
      #   host's context budget (a snippet-laden page is dear on a small local
      #   model); past it, ranking is moot and narrowing is the right move —
      #   which is what {header} steers the model toward.
      DEFAULT_LIMIT = 15
      MAX_LIMIT = 50

      # @return [String] the error for a search of an index that holds no mail,
      #   where "nothing found" would read as "doesn't exist".
      EMPTY_INDEX = "Thunderbird's mail index is empty, so there was nothing to search; this doesn't mean that the " \
                    "mail or contact doesn't exist. Tell the user to check that " \
                    "#{ThunderbirdDesktop::Profile::INDEXING_SETTING} is on in Thunderbird (on Fedora it starts off), " \
                    'then to leave Thunderbird open while it indexes.'

      # @return [String] the folder property that has Thunderbird index it, as
      #   its Properties window labels it.
      INCLUDE_SETTING = '"Include messages in this folder in Global Search results"'

      # @return [String] opencode-shape description.
      DESCRIPTION = <<~DESC
        Search the user's local Thunderbird mail (subject, body, sender, recipients, attachment names) and return ranked matches.

        Usage:
        - Free-text query and/or filters (sender, recipient, subject, date range, folder) — both optional; supply at least one.
        - Multiple words match broadly (any of them), and the best-matching messages rank first — so extra words widen the net and improve ranking rather than requiring all to appear.
        - With no query, the filters alone list matches newest-first — e.g. the latest mail from a sender is from="alice@acme.com" with no query.
        - Reads Thunderbird's own local index — local folders only; it never connects to any mail server.
        - Returns the best matches with a snippet and a stable id; read a match in full with the `thunderbird_mail_read` tool.
        - Spam and Junk are not searched. When a Trash folder was not searched either, the result ends by saying so.
      DESC

      # @param backend [ThunderbirdDesktop::Gloda::Mail] the mail backend.
      # @param profile [ThunderbirdDesktop::Profile] whose accounts own the folders, a Trash the
      #   search left out among them.
      # @return [MailSearch]
      def initialize(backend:, profile:)
        @backend = backend
        @profile = profile
        @trash = ThunderbirdDesktop::UnsearchedTrash.new(backend:, profile:)
        super(
          name: 'thunderbird_mail_search',
          description: DESCRIPTION,
          parameters: Parameters.build { |p|
            p.optional_string :query, 'Words or a phrase to find, e.g. "invoice from acme". Omit to list by the filters alone (newest first).'
            p.optional_string :from, 'Only mail whose sender contains this, e.g. "alice@acme.com".'
            p.optional_string :to, 'Only mail whose recipients contain this, e.g. "me@example.com".'
            p.optional_string :subject, 'Only mail whose subject contains this, e.g. "receipt".'
            p.optional_string :after, 'Only mail on/after this date, e.g. "2026-01-01".'
            p.optional_string :before, 'Only mail on/before this date, e.g. "2026-06-30".'
            p.optional_string :folder, 'Only mail in this folder, e.g. "inbox". "inbox", "sent" and "trash" work in any ' \
                                       'language and cover every account: prefer them for those folders, whatever ' \
                                       'the user calls them. Any other folder goes by its name or path, e.g. ' \
                                       '"Projects/2026", as search results and the `thunderbird_mail_folders` tool show it.'
            p.optional_integer :limit, "Max matches (default #{DEFAULT_LIMIT}, max #{MAX_LIMIT}), e.g. 10."
          },
          execute: lambda { |query: nil, from: nil, to: nil, subject: nil,
                             after: nil, before: nil, folder: nil, limit: DEFAULT_LIMIT|
            MailSearch.run_search(backend: @backend, profile: @profile, trash: @trash, query:, from:, to:, subject:,
                                  after:, before:, folder:, limit:)
          },
          trifecta_legs: Pikuri::Thunderbird::INBOUND_LEGS
        )
      end

      # @return [Pikuri::Tool::Result] the hits (+"Found 8 messages"+ — the
      #   count only: a subject line is whatever the sender wrote), or
      #   {Pikuri::Tool::Result.error}, an index without any mail included:
      #   "no match" there would have the model tell the user that a mail it
      #   never could see doesn't exist. A folder nothing can be found in is an
      #   error for the same reason.
      def self.run_search(backend:, profile:, trash:, query:, from:, to:, subject:, after:, before:, folder:, limit:)
        # Refuse a match-everything call: with no query and no filter this
        # would dump the whole mailbox newest-first. Every real request has at
        # least one criterion — steer the model to name one.
        if [query, from, to, subject, after, before, folder].all? { |v| v.to_s.strip.empty? }
          return Pikuri::Tool::Result.error('give at least one of query, from, to, subject, ' \
                                            'after, before, or folder to search for.')
        end

        limit = limit.to_i.clamp(1, MAX_LIMIT)
        begin
          after_t = DateHelpers.parse_after(after)
          before_t = DateHelpers.parse_before(before)
        rescue ArgumentError => e
          return Pikuri::Tool::Result.error("bad date filter (#{e.message}).")
        end
        unless folder.to_s.strip.empty?
          folders = ThunderbirdDesktop::MailFolder.all(backend:, profile:)
          wanted = folders.select { _1.named?(folder) }
          if wanted.none?(&:searched)
            stats = backend.stats
            log_empty(stats, profile, { query:, from:, to:, subject:, after:, before:, folder: })
            return Pikuri::Tool::Result.error(stats[:messages].zero? ? EMPTY_INDEX : folder_error(folder, wanted, folders))
          end
        end
        # Fetch one past the cap so a full page is distinguishable from an
        # exhausted mailbox: getting limit+1 back means more exist, and the
        # header must say so — an LLM reads a full page as "that's everything"
        # and gives a silently incomplete answer. (Heavy Gmail label-dup can
        # false-negative if the (limit+1)th distinct match falls outside the
        # backend's over-fetch window; rare, accepted.)
        hits = backend.search(query:, limit: limit + 1, from:, to:, subject:,
                              after: after_t, before: before_t, folder_uris: wanted&.map(&:uri))
        # A Trash has its own note.
        excluded = wanted.to_a.reject { _1.searched || _1.named?('trash') }
        notes = [(excluded_note(excluded) if excluded.any?), trash_note(trash.account_names)].compact
        if hits.empty?
          stats = backend.stats
          log_empty(stats, profile, { query:, from:, to:, subject:, after:, before:, folder: })
          return Pikuri::Tool::Result.error(EMPTY_INDEX) if stats[:messages].zero?

          empty = query.to_s.strip.empty? ? 'No mail matched those filters.' \
                                          : "No matching mail found for #{query.inspect}."
          return Pikuri::Tool::Result.new(content: [empty, *notes].join("\n\n"), summary: 'Found 0 messages')
        end

        has_more = hits.size > limit
        hits = hits.first(limit)
        Pikuri::Tool::Result.new(
          content: [header(hits, has_more:, listing: query.to_s.strip.empty?), *hits.map { |h| render(h) }, *notes].join("\n\n"),
          summary: "Found #{Pikuri::Tool.pluralize(hits.size, 'message')}#{'+' if has_more}"
        )
      rescue ThunderbirdDesktop::DatabaseSnapshot::TornError => e
        Pikuri::Tool::Result.error(e.message)
      end

      # Why no folder can be searched: none has the name, or Thunderbird keeps
      # every one that has out of its index. "No mail matched" there would have
      # the model report an empty folder.
      #
      # @param folder [String] the name the model gave.
      # @param wanted [Array<ThunderbirdDesktop::MailFolder>] those it names.
      # @param folders [Array<ThunderbirdDesktop::MailFolder>] every one.
      # @return [String]
      def self.folder_error(folder, wanted, folders)
        if wanted.empty?
          return "no mail folder is named #{folder.inspect}.\nThe folders are:\n#{MailFolders.listing(folders)}"
        end

        excluded_note(wanted)
      end
      private_class_method :folder_error

      # The model tells a spam folder by its name, in any language: Gloda
      # doesn't say which one it is. Ticking the setting there would be bad
      # advice, as Gloda still skips what is marked as spam, so a search would
      # then find nothing without a word.
      #
      # @param folders [Array<ThunderbirdDesktop::MailFolder>] those Thunderbird keeps out of its index.
      # @return [String]
      def self.excluded_note(folders)
        names = folders.map { "#{_1.path} (#{_1.account})" }.join(', ')
        "Thunderbird keeps #{names} out of its search index, so mail there can't be searched. Spam is never " \
          'searched: for a spam or junk folder, tell the user to look there in Thunderbird. For any other folder, ' \
          'tell the user how to include it: in Thunderbird, right-click the folder, Properties, tick ' \
          "#{INCLUDE_SETTING}."
      end
      private_class_method :excluded_note

      # Tells a search that rightly found nothing from one that reads the wrong
      # or an unfinished index. It names which arguments the model gave, never
      # their values, and counts the folders without naming them: a log line
      # carries nothing the user or the model wrote. Finding nothing is often
      # the right answer, so it's no warning unless the index is empty.
      #
      # @param stats [Hash{Symbol => Object}] {ThunderbirdDesktop::Gloda::Mail#stats}.
      # @param profile [ThunderbirdDesktop::Profile]
      # @param args [Hash{Symbol => String, nil}] the search's arguments.
      # @return [void]
      def self.log_empty(stats, profile, args)
        given = args.reject { |_, v| v.to_s.strip.empty? }.keys.join(', ')
        empty = stats[:messages].zero?
        hint = ". An empty index: Thunderbird is still to build it, or #{ThunderbirdDesktop::Profile::INDEXING_SETTING} is off, " \
               'as it is by default on Fedora'
        LOGGER.add(empty ? Logger::WARN : Logger::INFO,
                   "a mail search (#{given}) found nothing in #{profile.dir}, whose index holds " \
                   "#{Pikuri::Tool.pluralize(stats[:messages], 'message')}, #{stats[:downloaded]} of them with their " \
                   "text, in #{Pikuri::Tool.pluralize(stats[:folders], 'folder')}, #{stats[:never_indexed]} of them " \
                   "never indexed; newest message: #{stats[:newest]&.strftime('%Y-%m-%d') || 'none'}" \
                   "#{hint if empty}")
      end
      private_class_method :log_empty

      # The leading line: affirm completeness when every match fit ("all
      # shown", so the model can trust the set), or — when capped — name the
      # two levers that get the rest. Adding query words is deliberately *not*
      # one: the search ORs its terms, so more words widen the net. The
      # recall-first principle itself rides the prompt snippet
      # ({Extension::INBOUND_USAGE}); this is the terse per-search reminder.
      #
      # Fuzzy on purpose ("more exist", not the total one +COUNT(DISTINCT)+
      # would give): an exact number over an OR-recall corpus reads as
      # false precision — "you have 47 emails about X", where 47 is a loose
      # any-word tally. For the same reason there is no +page+ param:
      # +bm25, date DESC+ isn't offset-stable across snapshot refreshes, and
      # paging tempts the model to walk on instead of narrowing.
      #
      # A listing (no query) is newest-first instead of ranked, so there the
      # last hit's date does continue it, and the header spells out the
      # +before+ to pass. To the second, since the hits print minutes and a
      # +before+ of "10:32" would skip what else came in during 10:32; the
      # bound is inclusive, hence the repeated last hit.
      #
      # @param hits [Array<Hash>] the hits actually rendered, at least one.
      # @param has_more [Boolean] whether more matched than fit.
      # @param listing [Boolean] whether the call had no query.
      # @return [String]
      def self.header(hits, has_more:, listing:)
        shown = hits.size
        order = listing ? 'newest first' : 'best first'
        return "#{shown} match#{shown == 1 ? '' : 'es'} (#{order}, all shown):" unless has_more

        oldest = hits.last[:date]
        if listing && oldest
          return "Newest #{shown} matches (newest first) — more exist. For the next older ones, repeat the " \
                 "call with before=\"#{oldest.getlocal.strftime('%Y-%m-%d %H:%M:%S')}\" (the last match " \
                 "here comes up again). Or raise limit (up to #{MAX_LIMIT}), or narrow with " \
                 'from/to/subject/date/folder.'
        end

        "Top #{shown} matches (#{order}) — more exist. To see them, raise limit " \
          "(up to #{MAX_LIMIT}) or narrow with from/to/subject/date/folder. Adding " \
          'query words matches more mail (any word), so it will not narrow.'
      end
      private_class_method :header

      # On every result, not only an empty one: the query's words are ORed, so a
      # search for a deleted mail usually still finds something else. And in the
      # result rather than {DESCRIPTION}, which is fixed when the agent starts
      # and would outlive the user turning Trash on.
      #
      # @param names [Array<String>] from {ThunderbirdDesktop::UnsearchedTrash#account_names}.
      # @return [String, nil] +nil+ when every Trash was searched.
      def self.trash_note(names)
        return if names.empty?

        "Not searched: the Trash of #{names.join(', ')}. If the mail may have been deleted, tell the user " \
          'how to include it: in Thunderbird, right-click that Trash folder, Properties, tick ' \
          "#{INCLUDE_SETTING}."
      end
      private_class_method :trash_note

      # @param hit [Hash]
      # @return [String]
      def self.render(hit)
        <<~HIT.chomp
          #{hit[:subject].to_s.strip.empty? ? '(no subject)' : hit[:subject].strip}
            from: #{hit[:from]}  |  #{DateHelpers.short_datetime(hit[:date])}  |  folder: #{hit[:folder]}
            id: #{hit[:message_id]}
            #{hit[:snippet]}
        HIT
      end
      private_class_method :render
    end
  end
end
