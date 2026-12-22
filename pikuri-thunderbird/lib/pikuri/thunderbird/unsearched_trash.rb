# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # Says whose Trash a mail search didn't cover, so {MailSearch} can tell the
    # user how to turn it on:
    #
    #   trash = UnsearchedTrash.new(backend: gloda_mail, profile: profile)
    #   trash.account_names   # => ["alex@novak.example"], or [] once it is indexed
    #
    # Thunderbird leaves Trash out of Gloda until the user ticks "Include
    # messages in this folder in Global Search results" in its Properties, one
    # folder at a time, hence a list of accounts.
    #
    # == Implementation details
    #
    # Only a Trash Gloda lists as never indexed counts: one it has no row for,
    # or whose account +prefs.js+ doesn't know, is left out rather than guessed
    # at.
    #
    # A local Trash with nothing in it is left out too. Every profile has a
    # Local Folders Trash, most never used, and naming it would keep the hint
    # up for a user who already turned their IMAP one on. An IMAP Trash can't
    # be checked so: without its bodies downloaded it has no mbox, however full.
    #
    # Sharing: +P_shared_locked+ — no state of its own; {Gloda} locks.
    class UnsearchedTrash
      # @param backend [Gloda::Mail]
      # @param profile [Profile]
      # @return [UnsearchedTrash]
      def initialize(backend:, profile:)
        @backend = backend
        @profile = profile
        @store = MessageStore.new(profile:)
      end

      # @return [Array<String>] the accounts, as Thunderbird's folder pane
      #   names them.
      # @raise [DatabaseSnapshot::TornError] when Thunderbird is busy and no
      #   copy of its index exists yet.
      def account_names
        accounts = Accounts.read(@profile)
        uris = @backend.never_indexed_folder_uris.select { accounts.trash?(_1) }
        uris.reject! { !_1.start_with?('imap:') && @store.empty?(_1) }
        uris.map do |uri|
          server = accounts.server_for(uri)
          server['name'] || server['userName']
        end.uniq
      end
    end
  end
end
