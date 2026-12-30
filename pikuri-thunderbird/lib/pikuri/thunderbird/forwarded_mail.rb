# frozen_string_literal: true

require 'stringio'

module Pikuri
  module Thunderbird
    # A forwarded email (a +message/rfc822+ attachment) as text, laid out
    # like +thunderbird_mail_read+ shows a message, its attachments numbered
    # under the forward's own handle (+"2"+ here), so +"2.1"+ reads the CV:
    #
    #   ForwardedMail.render(part.decoded, handle: '2')
    #   # => Subject: Application: junior developer
    #   #    From: "Lea Mäkinen" <lea@example.com>
    #   #    To: Tomas Horák <tomas@novak.example>
    #   #    Date: 2026-11-09 22:14
    #   #    Attachments:
    #   #      2.1. Lea_Mäkinen_CV.docx (application/vnd.openxmlformats-…, 5.1 kB)
    #   #
    #   #    Hello Tomas, …
    #
    # {ThunderbirdDesktop::ForwardedMail} takes the mail apart; this words it.
    module ForwardedMail
      # @param bytes [String] the +message/rfc822+ part's decoded body.
      # @param handle [String] the forward's own attachment handle, e.g.
      #   +"2"+ or +"2.1"+; prefixes the numbers in the listing.
      # @return [String] headers, attachment list and text body.
      def self.render(bytes, handle:)
        forward = ThunderbirdDesktop::ForwardedMail.parse(bytes)
        mail = forward.mail
        attachments = forward.attachments

        headers = [['Subject', forward.subject], ['From', field(mail, :from)], ['To', field(mail, :to)],
                   ['Cc', field(mail, :cc)], ['Date', date(mail)]]
        lines = headers.filter_map { |name, value| "#{name}: #{clean(value)}" if value && !value.to_s.empty? }
        lines << (attachments.empty? ? 'Attachments: (none)' : "Attachments:\n#{listing(attachments, handle)}")
        "#{lines.join("\n")}\n\n#{body(forward.body_parts)}"
      end

      # The numbered listing under +handle+, also quoted back for a wrong
      # number:
      #
      #   listing(ThunderbirdDesktop::ForwardedMail.parse(bytes).attachments, '2')
      #   # =>   2.1. Lea_Mäkinen_CV.docx (application/vnd.openxmlformats-…, 5.1 kB)
      #   #      2.2. Fwd.eml (forwarded email)
      #
      # @param attachments [Array<ThunderbirdDesktop::ForwardedMail::Attachment>]
      # @param handle [String] the forward's own handle.
      # @return [String] one indented line per attachment.
      def self.listing(attachments, handle)
        attachments.each_with_index.map { |a, i| "  #{handle}.#{i + 1}. #{describe(a)}" }.join("\n")
      end

      # Every plain-text leaf, one without a type included, or the first HTML one when there is none. HTML
      # renders through the {Pikuri::Extractor} registry: Markdown when
      # pikuri-web is loaded, raw markup otherwise.
      #
      # @param parts [Array<Mail::Part>] the body-text leaves, in order.
      # @return [String]
      def self.body(parts)
        plain = parts.reject { _1.mime_type == 'text/html' }
        return plain.map { _1.decoded.strip }.join("\n\n") unless plain.empty?

        html = parts.first or return '(no text body)'
        Pikuri::Extractor.extract(StringIO.new(html.decoded), content_type: 'text/html').strip
      end
      private_class_method :body

      # @param att [ThunderbirdDesktop::ForwardedMail::Attachment]
      # @return [String] +"cv.pdf (application/pdf, 5.1 kB)"+.
      def self.describe(att)
        name = clean(att.name)
        return "#{name} (forwarded email)" if att.content_type == 'message/rfc822'

        "#{name} (#{att.content_type}, #{Pikuri::Tool.format_bytes(att.part.body.decoded.bytesize)})"
      end
      private_class_method :describe

      # @param mail [Mail::Message]
      # @param name [Symbol]
      # @return [String, nil] the decoded header, or +nil+ when absent.
      def self.field(mail, name)
        mail[name]&.decoded
      end
      private_class_method :field

      # @param mail [Mail::Message]
      # @return [String, nil] +"2026-11-09 22:14"+, +"?"+ for one that is no date, or +nil+ when absent.
      def self.date(mail)
        return unless mail[:date]

        date = mail.date # a String when it can't be parsed
        DateHelpers.short_datetime(date.is_a?(DateTime) ? date.to_time : nil)
      rescue EncodingError, TypeError # an encoded word there that the mail gem can't decode
        DateHelpers.short_datetime(nil)
      end
      private_class_method :date

      # Sender-authored text on one line: a newline in a name would forge a
      # header line.
      #
      # @param text [String]
      # @return [String]
      def self.clean(text)
        text.to_s.gsub(/[[:cntrl:]]/, ' ')
      end
      private_class_method :clean
    end
  end
end
