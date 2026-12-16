defmodule Pinchflat.SponsorBlock.SegmentsTest do
  use ExUnit.Case, async: true

  import Mox

  alias Pinchflat.SponsorBlock.Segments

  setup :verify_on_exit!

  @id "CcTxty0yc6Q"

  test "returns sorted rounded marks for the same time line", %{test: _name} do
    expect(HTTPClientMock, :get_with_response, fn url, [], opts ->
      assert URI.parse(url).host == "sponsor.ajay.app"
      assert URI.decode_query(URI.parse(url).query)["videoID"] == @id
      assert opts[:max_bytes] > 0

      {:ok,
       %{
         status: 200,
         body:
           Jason.encode!([
             mark(20, 25, 60),
             mark(1.1734, 2, 60),
             mark(3, 4, 69),
             mark(20, 25, 60)
           ])
       }}
    end)

    assert {:ok, [{1173, 2000, "sponsor"}, {20_000, 25_000, "sponsor"}]} = Segments.fetch(@id, ["sponsor"], 60)
  end

  test "distinguishes no marks from a failed request" do
    expect(HTTPClientMock, :get_with_response, fn _, _, _ -> {:ok, %{status: 404}} end)
    expect(HTTPClientMock, :get_with_response, fn _, _, _ -> {:ok, %{status: 429}} end)

    assert {:ok, []} = Segments.fetch(@id, ["sponsor"], 60)
    assert {:error, {:sponsorblock_http_status, 429}} = Segments.fetch(@id, ["sponsor"], 60)
  end

  test "a mismatched listing cannot remove existing marks as if the API returned none" do
    expect(HTTPClientMock, :get_with_response, fn _, _, _ ->
      {:ok, %{status: 200, body: Jason.encode!([mark(2, 3, 80)])}}
    end)

    assert {:error, :no_usable_segments} = Segments.fetch(@id, ["sponsor"], 60)
  end

  defp mark(from, to, duration) do
    %{"segment" => [from, to], "category" => "sponsor", "actionType" => "skip", "videoDuration" => duration}
  end
end
