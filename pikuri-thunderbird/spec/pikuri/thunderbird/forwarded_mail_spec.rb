# frozen_string_literal: true

# How a forward reads; which parts are attachments is thunderbird_desktop's.
describe Pikuri::Thunderbird::ForwardedMail do
  # @param tree [String] the forwarded mail's MIME entity, boundaries "A", "B", "C".
  # @return [String] the whole mail.
  def mail(tree) = "From: sami@example.com\nSubject: Quote\nMIME-Version: 1.0\n#{tree}".gsub("\n", "\r\n")

  it 'numbers the attachments under the handle, and joins the plain text' do
    tree = <<~MIME
      Content-Type: multipart/mixed; boundary="A"

      --A
      Content-Type: text/plain

      your statement
      --A
      Content-Type: text/plain
      Content-Disposition: attachment

      account summary
      --A
      Content-Type: text/csv; name="statement.csv"

      invoice,total
      --A
      Content-Type: text/plain; name="notes.txt"
      Content-Disposition: inline; filename="notes.txt"

      no late fee
      --A
      Content-Type: application/octet-stream

      bytes
      --A
      Content-Type: text/plain

      Do not reply.
      --A--
    MIME

    out = described_class.render(mail(tree), handle: '3')
    assert_includes out, "Attachments:\n  3.1. Part 1.2 (text/plain, 15 B)\n  3.2. statement.csv (text/csv, 13 B)\n"
    assert_includes out, "your statement\n\nDo not reply."
    refute_includes out, 'account summary'
  end
end
