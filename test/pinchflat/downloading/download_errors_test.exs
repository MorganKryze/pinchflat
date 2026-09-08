defmodule Pinchflat.Downloading.DownloadErrorsTest do
  use Pinchflat.DataCase, async: true

  alias Pinchflat.Downloading.DownloadErrors

  # The exact strings yt-dlp emits, with the surrounding noise it emits them in. Matching
  # on a trimmed version would pass here and fail in production.
  @not_a_bot "ERROR: [youtube] abc123: Sign in to confirm you're not a bot. Use --cookies-from-browser or --cookies for the authentication."
  @your_age "ERROR: [youtube] abc123: Sign in to confirm your age. This video may be inappropriate for some users."
  @members "ERROR: [youtube] abc123: This video is available to this channel's members on level: Supporter."
  @unavailable "ERROR: [youtube] abc123: Video unavailable. This video is no longer available."

  describe "the two 'Sign in to confirm' messages" do
    test "are not the same thing" do
      # One prefix covered both for as long as this bug existed. They are opposites.
      assert DownloadErrors.classify(@not_a_bot) == :throttled
      assert DownloadErrors.classify(@your_age) == :age_restricted
    end

    test "a throttle is worth retrying and an age restriction is not" do
      assert DownloadErrors.retryable?(@not_a_bot)
      refute DownloadErrors.retryable?(@your_age)
    end

    test "cookies can fix an age restriction and cannot lift a throttle" do
      # Retrying a throttle with cookies spends twice the requests during a block and
      # presents an account's session at the worst possible moment.
      refute DownloadErrors.fixable_with_cookies?(@not_a_bot)
      assert DownloadErrors.fixable_with_cookies?(@your_age)
    end

    test "only the throttle stops the queues" do
      assert DownloadErrors.throttled?(@not_a_bot)
      refute DownloadErrors.throttled?(@your_age)
    end
  end

  describe "classify/1" do
    test "recognises the rest" do
      assert DownloadErrors.classify(@members) == :members_only
      assert DownloadErrors.classify(@unavailable) == :unavailable
    end

    test "does not guess" do
      assert DownloadErrors.classify("HTTP Error 500") == :unknown
      assert DownloadErrors.classify(nil) == :unknown
    end
  end

  describe "retryable?/1" do
    test "an unknown failure is retried" do
      # Upstream's behaviour, and the safer default: giving up on something that would
      # have worked loses a media item silently.
      assert DownloadErrors.retryable?("HTTP Error 500")
    end
  end

  describe "label/1" do
    test "gives something short enough to read in a table" do
      assert DownloadErrors.label(@not_a_bot) == "Throttled by YouTube"
      assert String.length(DownloadErrors.label(@members)) < 30
    end

    test "is nil for a message it does not know" do
      # No invented label: the raw text is shown instead, which is honest about the fact
      # that nothing here understood it.
      assert DownloadErrors.label("HTTP Error 500") == nil
    end
  end

  describe "throttle_pattern/0" do
    test "is what the throttle entry matches on" do
      # The health summary counts throttles in SQL, so it needs the string. If these two
      # ever disagreed, a backoff would trigger on something the counts never saw.
      assert DownloadErrors.classify(DownloadErrors.throttle_pattern()) == :throttled
    end
  end

  describe "the message yt-dlp actually writes" do
    # Copied from production logs, apostrophe included. Every other fixture in this repo
    # was typed by hand with an ASCII apostrophe, so every test agreed with the bug: on a
    # real instance `throttled?/1` was false for all fifty-four refusals in half an hour,
    # the backoff could not arm, and its threshold counted zero.
    @real_throttle "ERROR: [youtube] y1nTvXlf3Uo: Sign in to confirm you\u2019re not a bot. Use --cookies-from-browser or --cookies for the authentication. See https://github.com/yt-dlp/yt-dlp/wiki/FAQ#how-do-i-pass-cookies-to-yt-dlp"
    @real_members "ERROR: [youtube] abc: Join this channel to get access to members-only content like this video. This video is available to this channel\u2019s members on level: Patron."

    test "a throttle is recognised" do
      assert DownloadErrors.classify(@real_throttle) == :throttled
      assert DownloadErrors.throttled?(@real_throttle)
      assert DownloadErrors.retryable?(@real_throttle)
      refute DownloadErrors.fixable_with_cookies?(@real_throttle)
    end

    test "members-only is recognised" do
      # The other pattern with an apostrophe in it. This one failed quietly in the other
      # direction: the item stayed retryable forever and cookies were never offered.
      assert DownloadErrors.classify(@real_members) == :members_only
      refute DownloadErrors.retryable?(@real_members)
      assert DownloadErrors.fixable_with_cookies?(@real_members)
    end

    test "the ASCII spelling still works" do
      assert DownloadErrors.throttled?("Sign in to confirm you're not a bot")
    end
  end

  describe "the region block, and why it is not a verdict on the video" do
    # Copied from production logs, 2026-09-08. The 429 above the verdict is part of it:
    # a blob carries whatever yt-dlp printed on the way.
    @geo "WARNING: [youtube] Uj_u8wqwkwE: Unable to download webpage: HTTP Error 429: Too Many Requests\nERROR: [youtube] Uj_u8wqwkwE: The uploader has not made this video available in your country\nThis video is available in Andorra, Angola, Belgium, Switzerland, France, Luxembourg, Monaco"

    test "is recognised, and named" do
      # Nameless, a run of these looks like a catalogue rotting. Named, it says the exit
      # is in the wrong place - which is the whole diagnosis.
      assert DownloadErrors.classify(@geo) == :geo_blocked
      assert DownloadErrors.label(@geo) == "Blocked in this region"
    end

    test "is retryable and never permanent" do
      # The same request answers from a region the uploader allowed.
      assert DownloadErrors.retryable?(@geo)
      refute DownloadErrors.permanent?(@geo)
    end

    test "the list of allowed countries does not match the pattern" do
      # The blob says both "not made this video available in your country" and "This video
      # is available in <list>". A pattern of "available in" would match the second, which
      # decides nothing.
      refute DownloadErrors.classify("This video is available in Belgium, France") == :geo_blocked
    end

    test "cookies cannot move you to another country" do
      refute DownloadErrors.fixable_with_cookies?(@geo)
    end
  end

  describe "a private video" do
    @private_bare "ERROR: [youtube] 6ca6K0QJVcg: Private video"
    @private_full "ERROR: [youtube] HfQsOOCpvUM: Private video. Sign in if you\u2019ve been granted access to this video."

    test "is recognised in both the forms yt-dlp writes" do
      # Without an entry it was `:unknown`, so retryable, so tried twenty times. Three
      # items were looping on it in production before this existed.
      assert DownloadErrors.classify(@private_bare) == :private
      assert DownloadErrors.classify(@private_full) == :private
    end

    test "is permanent, and unambiguously so" do
      # Unlike `Video unavailable`, this string means one thing. That is exactly why it
      # can be permanent and that one cannot.
      refute DownloadErrors.retryable?(@private_bare)
      assert DownloadErrors.permanent?(@private_bare)
    end

    test "is worth a retry with cookies" do
      assert DownloadErrors.fixable_with_cookies?(@private_full)
    end
  end

  describe "permanent?/1 - the half that was fused to retryable?/1" do
    test "an unavailable video stops the retries WITHOUT being abandoned" do
      # The regression test for 2026-09-08. YouTube says `Video unavailable` for a deleted
      # video and for a region-blocked one alike: sixteen live videos were set aside for
      # good in twenty minutes because this was gated on `retryable?/1`.
      refute DownloadErrors.retryable?(@unavailable)
      refute DownloadErrors.permanent?(@unavailable)
    end

    test "the unambiguous verdicts are still permanent" do
      assert DownloadErrors.permanent?(@your_age)
      assert DownloadErrors.permanent?(@members)
    end

    test "nothing retryable is permanent" do
      # A contradiction here would mean setting aside something the worker still intends
      # to retry.
      for %{key: key, retryable: retryable, permanent: permanent} <- DownloadErrors.all() do
        refute retryable && permanent, "#{key} is both retryable and permanent"
      end
    end

    test "an unknown failure is neither" do
      # Retried now, reconsidered later, abandoned never. Reconsidering costs a request;
      # abandoning wrongly costs the video.
      assert DownloadErrors.retryable?("HTTP Error 500")
      refute DownloadErrors.permanent?("HTTP Error 500")
    end
  end

  describe "the patterns themselves" do
    test "are ASCII, so SQL and Elixir cannot disagree about them" do
      # `throttle_failures_since/1` matches in SQL, where the normalising in `find/1` is
      # not available. A pattern needing it would behave differently depending on who
      # asked - which is the shape of the bug that got here in the first place.
      for %{key: key, pattern: pattern} <- DownloadErrors.all() do
        assert pattern == for(<<c <- pattern>>, c < 128, into: "", do: <<c>>),
               "#{key} has a pattern SQL cannot match: #{inspect(pattern)}"
      end
    end

    test "none of them matches the age gate as well as the throttle" do
      age = "Sign in to confirm your age"

      assert DownloadErrors.classify(age) == :age_restricted
      refute DownloadErrors.throttled?(age)
    end
  end

  describe "warnings printed alongside the verdict" do
    # As it comes off a real instance: every refusal it recorded opens with this warning,
    # which used to be fatal on an older yt-dlp and is now only a note on the way past.
    @with_warning """
    WARNING: [youtube] y1nTvXlf3Uo: No title found in player responses; falling back to title from initial data
    ERROR: [youtube] y1nTvXlf3Uo: Sign in to confirm you\u2019re not a bot. Use --cookies-from-browser
    """

    test "the verdict decides, not the warning" do
      assert DownloadErrors.classify(@with_warning) == :throttled
    end

    test "a throttle in the text beats a verdict on the video" do
      message = """
      WARNING: [youtube] abc: Video unavailable in this format, trying another
      ERROR: [youtube] abc: Sign in to confirm you\u2019re not a bot.
      """

      # Both phrases are in the blob. "Video unavailable" is not retryable and would take
      # the item out of rotation for good; the throttle is the one that explains why
      # nothing was downloaded, and it clears on its own. First match wins and the throttle
      # is listed first, which is the whole reason the order in @errors is deliberate.
      assert DownloadErrors.classify(message) == :throttled
      assert DownloadErrors.retryable?(message)
    end
  end
end
