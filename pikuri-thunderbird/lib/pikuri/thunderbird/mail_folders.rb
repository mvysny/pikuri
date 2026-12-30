# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # The +thunderbird_mail_folders+ tool — lists the mailbox's folders by
    # account, each with the names +thunderbird_mail_search+'s +folder+ takes
    # ({ThunderbirdDesktop::MailFolder}):
    #
    #   alex@novak.example
    #     INBOX (also: Posteingang), 1204 messages
    #     Papierkorb (also: trash), not searched
    #
    # Inbound-only.
    #
    # Sharing: +P_shared_locked+ — no state of its own, and the {ThunderbirdDesktop::Gloda}
    # backend it queries locks; see that class's +== Sharing+.
    class MailFolders < Pikuri::Tool
      # @return [String] opencode-shape description.
      DESCRIPTION = <<~DESC
        List the folders of the user's local Thunderbird mail, grouped by account, with how many messages each holds.

        Usage:
        - Any name listed, the ones after "also:" included, works as the folder of the `thunderbird_mail_search` tool.
        - No need to call this for the inbox, sent mail or Trash: "inbox", "sent" and "trash" work there directly.
        - A folder marked "not searched" is one Thunderbird keeps out of its search index, so its mail can't be found.
        - A message kept in several folders counts in each, so the counts don't add up to the number of distinct messages.
      DESC

      # @param backend [ThunderbirdDesktop::Gloda::Mail] the mail backend.
      # @param profile [ThunderbirdDesktop::Profile] whose accounts own the folders.
      # @return [MailFolders]
      def initialize(backend:, profile:)
        @backend = backend
        @profile = profile
        super(
          name: 'thunderbird_mail_folders',
          description: DESCRIPTION,
          parameters: Parameters::EMPTY,
          execute: -> { MailFolders.run_list(backend: @backend, profile: @profile) },
          trifecta_legs: Pikuri::Thunderbird::INBOUND_LEGS
        )
      end

      # @return [Pikuri::Tool::Result] the listing (+"Found 12 folders"+), or
      #   {Pikuri::Tool::Result.error} while Thunderbird is too busy to read,
      #   or when its index holds no mail: it knows the folders before their
      #   mail, and "0 messages" would have the model report an empty mailbox.
      def self.run_list(backend:, profile:)
        folders = ThunderbirdDesktop::MailFolder.all(backend:, profile:)
        return Pikuri::Tool::Result.error(MailSearch::EMPTY_INDEX) if folders.sum(&:messages).zero?

        Pikuri::Tool::Result.new(content: listing(folders),
                                 summary: "Found #{Pikuri::Tool.pluralize(folders.size, 'folder')}")
      rescue ThunderbirdDesktop::DatabaseSnapshot::TornError => e
        Pikuri::Tool::Result.error(e.message)
      end

      # The folders grouped under their accounts, each with every name a search
      # takes; also quoted back for a name no folder has.
      #
      # @param folders [Array<ThunderbirdDesktop::MailFolder>]
      # @return [String]
      def self.listing(folders)
        folders.group_by(&:account).map { |account, own| [account, *own.map { "  #{line(_1)}" }].join("\n") }.join("\n")
      end

      # @param folder [ThunderbirdDesktop::MailFolder]
      # @return [String] e.g. +"INBOX (also: Posteingang), 1204 messages"+.
      def self.line(folder)
        names = folder.also.empty? ? folder.path : "#{folder.path} (also: #{folder.also.join(', ')})"
        "#{names}, #{folder.searched ? Pikuri::Tool.pluralize(folder.messages, 'message') : 'not searched'}"
      end
    end
  end
end
