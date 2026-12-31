# frozen_string_literal: true

module Pikuri
  module Thunderbird
    # The +thunderbird_contact_search+ tool — resolve a person's name (or a
    # partial address) to the email address(es) the user has actually
    # corresponded with, ranked by familiarity. Inbound-only (a pure read,
    # no egress leg), registered whenever Thunderbird's mail index is present — like mail
    # search, and independently useful ("what's Jon's address?").
    #
    # Its reason to exist is {MailCompose}: the user says "email Jon Snow a
    # summary," the model has a *name* and compose needs an *address*. Rather
    # than invent one (a mis-send / exfil risk) or stop to ask, resolve it
    # against the user's own correspondence graph via {ThunderbirdDesktop::Contacts#search}.
    # It returns *ranked candidates and never auto-picks* — a look-alike
    # sender of received mail can surface, so the human reviewing the To field
    # stays the last line (same posture as {ComposeGuard}).
    #
    # Sharing: +P_shared_locked+ — no state of its own, and the {ThunderbirdDesktop::Contacts}
    # it queries is safe to share.
    class ContactSearch < Pikuri::Tool
      # @return [Integer] default / max candidates returned (a short
      #   disambiguation list, not a mailbox scan).
      DEFAULT_LIMIT = 5
      MAX_LIMIT = 15

      # @return [String] opencode-shape description.
      DESCRIPTION = <<~DESC
        Resolve a person's name (or a partial address) to their email address(es), drawn from the user's own Thunderbird correspondence history.

        Usage:
        - Give a name ("Jon Snow"), an address or a domain ("acme.com") to find who the user has actually mailed or received mail from.
        - The start of each word is enough ("jon sn", "jon@ac"), but every word must match: if nothing is found, try fewer or shorter ones.
        - Returns ranked candidates as Name <address> with a familiarity signal — addresses the user has sent mail to rank highest — and never picks one for you.
        - Use it to fill a recipient before drafting mail, then confirm the address with the user: a look-alike sender can appear in received mail, so resolution alone is not proof.
        - Reads Thunderbird's own local index only; it never connects to any server.
      DESC

      # @param backend [ThunderbirdDesktop::Contacts] the contact resolver.
      # @return [ContactSearch]
      def initialize(backend:)
        @backend = backend
        super(
          name: 'thunderbird_contact_search',
          description: DESCRIPTION,
          parameters: Parameters.build { |p|
            p.required_string :query, 'A name or address to resolve, or the start of one, e.g. "Jon Snow".'
            p.optional_integer :limit, "Max candidates (default #{DEFAULT_LIMIT}, max #{MAX_LIMIT}), e.g. 5."
          },
          execute: lambda { |query:, limit: DEFAULT_LIMIT|
            ContactSearch.run_search(backend: @backend, query:, limit:)
          },
          trifecta_legs: Pikuri::Thunderbird::INBOUND_LEGS
        )
      end

      # @return [Pikuri::Tool::Result] the ranked candidates (+"Found 3
      #   contacts"+), the no-match line (+"Found 0 contacts"+), or
      #   {Pikuri::Tool::Result.error} while Thunderbird is too busy to read, or
      #   when its index holds no mail at all.
      def self.run_search(backend:, query:, limit:)
        limit = limit.to_i.clamp(1, MAX_LIMIT)
        candidates = backend.search(query:, limit:).hits
        if candidates.empty?
          return Pikuri::Tool::Result.new(content: "No contacts found matching #{query.inspect}.",
                                          summary: 'Found 0 contacts')
        end

        header = "#{candidates.size} contact#{candidates.size == 1 ? '' : 's'} (best first):"
        Pikuri::Tool::Result.new(
          content: [header, *candidates.map { |c| render(c) }].join("\n\n"),
          summary: "Found #{Pikuri::Tool.pluralize(candidates.size, 'contact')}"
        )
      rescue ThunderbirdDesktop::EmptyIndex
        Pikuri::Tool::Result.error(MailSearch::EMPTY_INDEX)
      rescue ThunderbirdDesktop::Error => e
        Pikuri::Tool::Result.error(e.message)
      end

      # @param c [ThunderbirdDesktop::Contacts::Contact]
      # @return [String]
      def self.render(c)
        who = c.name.to_s.empty? ? c.address : "#{c.name} <#{c.address}>"
        <<~CAND.chomp
          #{who}
            #{familiarity(c)}
        CAND
      end
      private_class_method :render

      # @param c [ThunderbirdDesktop::Contacts::Contact]
      # @return [String] the one-line familiarity signal (Sent history is the
      #   established-contact tell; received-only asks for a check).
      def self.familiarity(c)
        if c.sent.positive?
          "you have sent mail to this address #{c.sent}× (#{c.count} appearances in all) — an established contact."
        else
          "appears only in received mail (#{c.count}×); you have never sent here, so verify the address before using it."
        end
      end
      private_class_method :familiarity
    end
  end
end
