defmodule PinchflatWeb.ShareTargetTest do
  use ExUnit.Case, async: true

  alias PinchflatWeb.ShareTarget

  describe "new_source_params/1" do
    test "finds a YouTube video link that the app put in text" do
      assert {:ok, prefill} =
               ShareTarget.new_source_params(%{
                 "title" => "Building a tiny CPU",
                 "text" => "https://youtu.be/dQw4w9WgXcQ?si=AbCdEf123"
               })

      assert prefill == %{
               "original_url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
               "source_type" => "video",
               "custom_name" => "Building a tiny CPU",
               "download_members_only_media" => "false"
             }
    end

    test "prefers the url field and canonicalises Shorts" do
      assert {:ok, %{"original_url" => "https://www.youtube.com/watch?v=abcdefghijk", "source_type" => "video"}} =
               ShareTarget.new_source_params(%{
                 "url" => "https://m.youtube.com/shorts/abcdefghijk",
                 "text" => "https://youtu.be/dQw4w9WgXcQ"
               })
    end

    test "pulls the link out of a sentence and drops trailing punctuation" do
      assert {:ok, %{"original_url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ"}} =
               ShareTarget.new_source_params(%{"text" => "Look at this (https://youtu.be/dQw4w9WgXcQ)."})
    end

    test "unwraps the older Watch \"…\" on YouTube subject" do
      assert {:ok, %{"custom_name" => "Building a tiny CPU"}} =
               ShareTarget.new_source_params(%{
                 "title" => ~s(Watch "Building a tiny CPU" on YouTube),
                 "text" => "https://youtu.be/dQw4w9WgXcQ"
               })
    end

    test "ignores a title that is only the link" do
      assert {:ok, prefill} =
               ShareTarget.new_source_params(%{"title" => "https://youtu.be/dQw4w9WgXcQ"})

      refute Map.has_key?(prefill, "custom_name")
      assert prefill["original_url"] == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    end

    test "recognises playlists" do
      assert {:ok, %{"original_url" => "https://www.youtube.com/playlist?list=PL123abc", "source_type" => "playlist"}} =
               ShareTarget.new_source_params(%{"text" => "https://youtube.com/playlist?list=PL123abc&si=x"})
    end

    test "does not treat personal mixes as playlists" do
      assert {:ok, prefill} =
               ShareTarget.new_source_params(%{"text" => "https://www.youtube.com/playlist?list=RDabc"})

      assert prefill["original_url"] == "https://www.youtube.com/playlist?list=RDabc"
      refute Map.has_key?(prefill, "source_type")
    end

    test "recognises channel handles and channel IDs" do
      assert {:ok, %{"original_url" => "https://www.youtube.com/@SomeChannel", "source_type" => "channel"}} =
               ShareTarget.new_source_params(%{"text" => "https://youtube.com/@SomeChannel/videos?si=abc"})

      assert {:ok, %{"original_url" => "https://www.youtube.com/channel/UC123", "source_type" => "channel"}} =
               ShareTarget.new_source_params(%{"url" => "https://m.youtube.com/channel/UC123/featured"})
    end

    test "passes other sites through for automatic detection" do
      assert {:ok, prefill} = ShareTarget.new_source_params(%{"url" => "https://vimeo.com/123456"})

      assert prefill == %{"original_url" => "https://vimeo.com/123456", "download_members_only_media" => "false"}
    end

    test "returns an error when no link was shared" do
      assert :error = ShareTarget.new_source_params(%{"title" => "Just some words", "text" => ""})
      assert :error = ShareTarget.new_source_params(%{})
    end
  end
end
