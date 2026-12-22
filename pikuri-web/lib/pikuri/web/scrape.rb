# frozen_string_literal: true

module Pikuri
  module Web
    # Truncation policy and Tool spec for the +web_scrape+ tool. Scraping lives
    # in {Web::Scraper}; this wrapper applies a character cap and exposes the
    # result in OpenAI tool-call shape.
    module Scrape
      # @return [Integer] default character cap on the Markdown from {.visit}.
      #   Sized to cover most post-readability article bodies in full on the
      #   first call, so the LLM doesn't re-request and duplicate the prefix in
      #   its context. Genuinely long pages still get cut, and the marker invites
      #   a deliberate larger call.
      DEFAULT_MAX_CHARS = 20_000

      # @return [Integer] hard ceiling on {.visit}'s +max_chars+; requests above
      #   it are clamped silently so the LLM can't dump an arbitrarily large page.
      MAX_MAX_CHARS = 100_000

      # On-disk cache for {.visit}. A method so specs can swap {UrlCache::NULL}.
      #
      # @return [UrlCache::OnDisk, #fetch]
      CACHE = UrlCache::OnDisk.new(ttl: UrlCache::DEFAULT_TTL, dir: "#{UrlCache::ROOT_DIR}/web_scrape")
      # Accessor for {CACHE}; specs swap in {UrlCache::NULL} or an isolated cache.
      #
      # @return [UrlCache::OnDisk, #fetch]
      def self.cache
        CACHE
      end

      # Fetch +url+ via {Web::Scraper} and truncate the rendered Markdown to
      # +max_chars+. The full Markdown is cached on disk keyed by URL (repeat
      # visits skip the network and extraction); +max_chars+ is *not* in the key
      # (values share one entry, truncation runs after the lookup).
      # {Scraper::FetchError} is caught outside +cache.fetch+ and returned as
      # +"Error: ..."+ (so the LLM can retry a different URL) — never persisted;
      # other exceptions bubble up.
      #
      # @param url [String] absolute HTTP(S) URL
      # @param max_chars [Integer] Markdown cap, clamped to +[1, {MAX_MAX_CHARS}]+;
      #   default {DEFAULT_MAX_CHARS}. Over the cap, output is cut with a marker.
      # @return [Tool::Result] the Markdown, possibly truncated (+"Scraped 12.4
      #   kB"+), or {Pikuri::Tool::Result.error} on a recoverable fetch failure
      def self.visit(url, max_chars: DEFAULT_MAX_CHARS)
        max_chars = max_chars.clamp(1, MAX_MAX_CHARS)
        markdown = cache.fetch(url) { Scraper.visit(url) }
        Tool::Result.new(content: truncate(markdown, max_chars),
                         summary: Scraper.transfer_summary(verb: 'Scraped', full: markdown,
                                                           max_chars: max_chars))
      rescue Scraper::FetchError => e
        Tool::Result.error(e.message)
      end

      # Cut +markdown+ to at most +max_chars+, appending a marker with the
      # original length when truncation happens.
      #
      # @param markdown [String] full Markdown text
      # @param max_chars [Integer] cap; assumed already clamped
      # @return [String]
      def self.truncate(markdown, max_chars)
        return markdown if markdown.length <= max_chars

        "#{markdown[0, max_chars]}\n\n" \
          "... [truncated at #{max_chars} of #{markdown.length} chars; " \
          'call again with a larger `max_chars` to see more]'
      end
    end

    # Webpage download + Markdown conversion tool — a thin wrapper over
    # {Web::Scrape.visit} in OpenAI tool-call shape.
    #
    # Sharing: +P_shared_benign+ — as {Web::FETCH}: no per-agent state, but
    # {Scrape::CACHE} is process-wide and on disk, so one agent's scrape
    # answers another's within the TTL. See {Pikuri::Web::UrlCache::OnDisk}.
    #
    # @return [Tool]
    SCRAPE = Tool.new(
      name: 'web_scrape',
      description: <<~DESC,
        Scrapes the rendered webpage or text file at the given URL and returns its main content as Markdown.

        Usage:
        - Use for HTML pages where you want readable content — readability extraction strips nav, sidebars, and boilerplate.
        - For raw textual payloads (JSON, CSV, robots.txt, source files), use the `fetch` tool instead, if you have it — it returns bytes verbatim, while this one would corrupt them with a Markdown pass.
        - A Single Page App may return very little or no content. Do NOT retry with a larger max_chars; try a different URL instead.
      DESC
      parameters: Tool::Parameters.build { |p|
        p.required_string :url,
                          'Absolute URL of the webpage to scrape, including ' \
                          'the scheme, e.g. "https://example.com/article".'
        p.optional_integer :max_chars,
                           'Maximum number of characters of Markdown to ' \
                           "return. Defaults to #{Scrape::DEFAULT_MAX_CHARS}; hard-capped at " \
                           "#{Scrape::MAX_MAX_CHARS}. When the page is longer than this, " \
                           'output is cut and a marker reports the full ' \
                           'length.'
      },
      execute: ->(url:, max_chars: Scrape::DEFAULT_MAX_CHARS) {
        Scrape.visit(url, max_chars: max_chars)
      },
      # Exactly {TrifectaLegs::ASSUMED}, and the archetype it was named for: the
      # page is authored by whoever runs the site, and the model picks the URL,
      # so the request is itself an outbound channel.
      trifecta_legs: Pikuri::Tool::TrifectaLegs::ASSUMED
    )
  end
end
