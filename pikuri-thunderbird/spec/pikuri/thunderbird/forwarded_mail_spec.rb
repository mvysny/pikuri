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

  it 'shows a text without a Content-Type as it is, not as HTML' do
    out = described_class.render("Subject: Hi\r\n\r\nHello <b> & *stars*\r\n", handle: '3')
    assert out.end_with?("\n\nHello <b> & *stars*"), out
  end

  it 'reads a subject that has an encoded word beside raw Latin-1' do
    out = described_class.render("Subject: =?UTF-8?Q?Fakt=C3=BAra?= za \xE8aj\r\n\r\nHi\r\n".b, handle: '3')
    assert_includes out, "Subject: Faktúra za \uFFFDaj\n"
  end

  it 'reads the people of a mail whatever its sender put there' do
    out = described_class.render("Subject: =?UTF-8?Q?Fakt=C3=BAra?=\r\n" \
                                 "From: =?UTF-8?Q?Fakt=C3=BAra?= \xE8aj <a@x.example>\r\n" \
                                 "To: J\xF6rg <b@x.example>\r\nCc: =?internal?Q?Hi?= <c@x.example>\r\n\r\nHi\r\n".b, handle: '3')
    assert out.valid_encoding?
    assert_match(/^Subject: Faktúra\nFrom: .*<a@x\.example>\nTo: .*<b@x\.example>\nCc: .*<c@x\.example>\n/, out)
  end

  it 'shows a Date that is none as "?", and none for a mail without one' do
    ['rubbish', 'Mon, 99 Foo 2026 25:61:00 +0200', "J\xF6rg", '=?internal?Q?Hi?=', "=?UTF-8?Q?=C3=BA?= \xE8"].each do |date|
      out = described_class.render("Subject: Hi\r\nDate: #{date}\r\n\r\nHi\r\n".b, handle: '3')
      assert_includes out, "Subject: Hi\nDate: ?\n"
    end
    refute_includes described_class.render("Subject: Hi\r\n\r\nHi\r\n", handle: '3'), 'Date:'
  end
end
