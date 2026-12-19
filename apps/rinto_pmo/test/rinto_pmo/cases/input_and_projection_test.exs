defmodule RintoPMO.Cases.InputAndProjectionTest do
  use ExUnit.Case, async: true

  alias RintoPMO.Cases.{Case, Input, Projection}

  defp valid_register(overrides \\ %{}) do
    Map.merge(
      %{
        "title" => "Keep legacy HTTP response shape",
        "conditions" => "Old mobile clients cannot be upgraded this quarter.",
        "options" => ["Break API immediately", "Keep additive fields until Q3"],
        "decision" => "Keep additive fields until Q3.",
        "rationale" => "Zero client breakage outweighs minor payload redundancy.",
        "decided_by" => %{
          "mode" => "human",
          "people" => [%{"kind" => "human", "label" => "Kenton", "actor_id" => nil}],
          "basis" => %{
            "source_index" => 1,
            "note" => "Kenton approved additive compatibility in chat."
          }
        },
        "sources" => [
          %{
            "kind" => "chat",
            "locator" => "chat:room-arch#msg-901",
            "version" => "msg-901-rev-1"
          }
        ],
        "request_id" => UUIDv7.generate()
      },
      overrides
    )
  end

  describe "Input.parse_register/1" do
    test "accepts standalone chat source without issue or draft book" do
      assert {:ok, %{editable: editable, request_id: req_id}} =
               Input.parse_register(valid_register())

      assert byte_size(req_id) == 36
      assert editable["title"] == "Keep legacy HTTP response shape"

      assert [%{"actor_id" => nil, "kind" => "human", "label" => "Kenton"}] =
               editable["decided_by"]["people"]
    end

    test "enforces exact 12,288-byte compact UTF-8 JSON boundary with explicit actor_id: null" do
      base = valid_register()
      {:ok, %{editable: canonical}} = Input.parse_register(base)
      base_bytes = Input.editable_payload_bytes(canonical)
      # Verify actor_id is explicitly serialized as null (not omitted)
      encoded = JSON.encode!(Input.canonical_editable_payload(canonical))
      assert encoded =~ "\"actor_id\":null"

      pad_needed = 12_288 - base_bytes

      exact =
        Map.put(base, "rationale", canonical["rationale"] <> String.duplicate("a", pad_needed))

      assert {:ok, %{editable: ok_ed}} = Input.parse_register(exact)
      assert Input.editable_payload_bytes(ok_ed) == 12_288

      over =
        Map.put(
          base,
          "rationale",
          canonical["rationale"] <> String.duplicate("a", pad_needed + 1)
        )

      assert {:error, :case_payload_too_large, %{required_bytes: 12_289, max_bytes: 12_288}} =
               Input.parse_register(over)
    end

    test "rejects blank fields, null bytes, >240B title, and 0 or 13 options/sources" do
      assert {:error, :validation_error, %{"title" => _}} =
               Input.parse_register(valid_register(%{"title" => "   "}))

      assert {:error, :validation_error, %{"title" => _}} =
               Input.parse_register(valid_register(%{"title" => String.duplicate("汉", 81)}))

      assert {:ok, _} =
               Input.parse_register(valid_register(%{"title" => String.duplicate("汉", 80)}))

      assert {:error, :validation_error, %{"conditions" => _}} =
               Input.parse_register(valid_register(%{"conditions" => "bad\0text"}))

      assert {:error, :validation_error, %{"options" => _}} =
               Input.parse_register(valid_register(%{"options" => []}))

      assert {:error, :validation_error, %{"options" => _}} =
               Input.parse_register(
                 valid_register(%{"options" => for(i <- 1..13, do: "opt #{i}")})
               )

      assert {:error, :validation_error, %{"options.1" => _}} =
               Input.parse_register(valid_register(%{"options" => ["ok", "   "]}))

      assert {:error, :validation_error, %{"sources" => _}} =
               Input.parse_register(valid_register(%{"sources" => []}))

      assert {:error, :validation_error, %{"sources" => _}} =
               Input.parse_register(
                 valid_register(%{
                   "sources" =>
                     for(
                       i <- 1..13,
                       do: %{"kind" => "chat", "locator" => "m#{i}", "version" => "v#{i}"}
                     )
                 })
               )
    end

    test "validates decided_by modes, deduplication, and basis.source_index with flat dot-path errors" do
      # human mode with agent
      bad_human =
        valid_register(%{
          "decided_by" => %{
            "mode" => "human",
            "people" => [%{"kind" => "agent", "label" => "Bot"}],
            "basis" => %{"source_index" => 1, "note" => "note"}
          }
        })

      assert {:error, :validation_error, %{"decided_by.people" => _}} =
               Input.parse_register(bad_human)

      # agent mode with human
      bad_agent =
        valid_register(%{
          "decided_by" => %{
            "mode" => "agent",
            "people" => [%{"kind" => "human", "label" => "Kenton"}],
            "basis" => %{"source_index" => 1, "note" => "note"}
          }
        })

      assert {:error, :validation_error, %{"decided_by.people" => _}} =
               Input.parse_register(bad_agent)

      # joint mode missing one kind
      bad_joint =
        valid_register(%{
          "decided_by" => %{
            "mode" => "joint",
            "people" => [%{"kind" => "human", "label" => "Kenton"}],
            "basis" => %{"source_index" => 1, "note" => "note"}
          }
        })

      assert {:error, :validation_error, %{"decided_by.people" => _}} =
               Input.parse_register(bad_joint)

      # joint mode valid
      good_joint =
        valid_register(%{
          "decided_by" => %{
            "mode" => "joint",
            "people" => [
              %{"kind" => "human", "label" => "Kenton"},
              %{"kind" => "agent", "label" => "Mei Ning"}
            ],
            "basis" => %{"source_index" => 1, "note" => "Joint trade-off on locking"}
          }
        })

      assert {:ok, _} = Input.parse_register(good_joint)

      # duplicate person
      dup_person =
        valid_register(%{
          "decided_by" => %{
            "mode" => "human",
            "people" => [
              %{"kind" => "human", "label" => "Kenton"},
              %{"kind" => "human", "label" => "kenton"}
            ],
            "basis" => %{"source_index" => 1, "note" => "note"}
          }
        })

      assert {:error, :validation_error, %{"decided_by.people.1" => _}} =
               Input.parse_register(dup_person)

      # basis.source_index out of bounds (0 and > length)
      for idx <- [0, 2] do
        bad_basis =
          put_in(valid_register(), ["decided_by", "basis", "source_index"], idx)

        assert {:error, :validation_error, %{"decided_by.basis.source_index" => _}} =
                 Input.parse_register(bad_basis)
      end
    end

    test "rejects mutable source versions and validates kind-specific version formats" do
      for bad_ver <- [
            "latest",
            "LATEST",
            "main",
            "master",
            "HEAD",
            "最新版",
            "最新",
            "https://example.com/doc"
          ] do
        input =
          valid_register(%{
            "sources" => [%{"kind" => "chat", "locator" => "room-1", "version" => bad_ver}]
          })

        assert {:error, :validation_error, %{"sources.0.version" => _}} =
                 Input.parse_register(input)
      end

      uuid = UUIDv7.generate()
      rev = UUIDv7.generate()
      sha40 = String.duplicate("a", 40)

      assert {:ok, _} =
               Input.parse_register(
                 valid_register(%{
                   "sources" => [
                     %{"kind" => "document", "locator" => uuid, "version" => rev},
                     %{"kind" => "draft", "locator" => "#{uuid}/#{rev}", "version" => "2"},
                     %{"kind" => "issue", "locator" => "RINTO-19", "version" => "0"},
                     %{"kind" => "code", "locator" => "pmo_backend", "version" => sha40}
                   ]
                 })
               )

      assert {:error, :validation_error, %{"sources.0.version" => _}} =
               Input.parse_register(
                 valid_register(%{
                   "sources" => [
                     %{"kind" => "code", "locator" => "pmo_backend", "version" => "a1f9113"}
                   ]
                 })
               )

      assert {:error, :validation_error, %{"sources.0.version" => _}} =
               Input.parse_register(
                 valid_register(%{
                   "sources" => [%{"kind" => "draft", "locator" => "b/d", "version" => "0"}]
                 })
               )
    end
  end

  describe "Input.parse_update/1, list filters, cursors, and LIKE escaping" do
    test "rejects blank/over-300B note, null clears, unknown/mark/delete patch fields, and bad seq" do
      assert {:error, :validation_error, %{"correction_note" => _}} =
               Input.parse_update(%{
                 "expected_seq" => 1,
                 "patch" => %{},
                 "correction_note" => "  "
               })

      assert {:error, :validation_error, %{"correction_note" => _}} =
               Input.parse_update(%{
                 "expected_seq" => 1,
                 "patch" => %{},
                 "correction_note" => String.duplicate("字", 101)
               })

      assert {:error, :validation_error, %{"title" => _}} =
               Input.parse_update(%{
                 "expected_seq" => 1,
                 "patch" => %{"title" => nil},
                 "correction_note" => "fix typo"
               })

      for forbidden <- ["pending_delete", "seq", "delete", "created_by"] do
        assert {:error, :validation_error, %{"fields" => _}} =
                 Input.parse_update(%{
                   "expected_seq" => 1,
                   "patch" => %{forbidden => true},
                   "correction_note" => "bad"
                 })
      end

      for bad_seq <- [nil, 0, -1, "abc", 1.5] do
        assert {:error, :validation_error, %{"expected_seq" => _}} =
                 Input.parse_expected_seq(bad_seq)
      end
    end

    test "enforces list/search query rules, cursor query binding, and literal LIKE escaping" do
      assert {:error, :validation_error, %{"q" => _}} =
               Input.parse_list_filters(%{"q" => "abc"}, :list)

      assert {:error, :validation_error, %{"q" => _}} =
               Input.parse_list_filters(%{"q" => "   "}, :search)

      assert {:error, :validation_error, %{"q" => _}} =
               Input.parse_list_filters(%{"q" => String.duplicate("a", 257)}, :search)

      assert {:error, :validation_error, %{"label_match" => _}} =
               Input.parse_list_filters(%{"label_match" => "any"}, :list)

      cursor =
        Input.encode_cursor({:cases, :list, nil, nil, nil, nil}, %{
          "t" => "2026-12-19T00:00:00Z",
          "id" => UUIDv7.generate()
        })

      assert {:ok, _} = Input.decode_cursor(cursor, {:cases, :list, nil, nil, nil, nil}, ~w(t id))

      assert {:error, :validation_error, %{"cursor" => _}} =
               Input.decode_cursor(cursor, {:cases, :list, nil, true, nil, nil}, ~w(t id))

      assert Input.escape_like("100%_a\\b") == "100\\%\\_a\\\\b"
    end
  end

  describe "Projection.truncate_utf8/2 and summary/1" do
    test "truncates multi-byte UTF-8 and emoji on grapheme boundaries <= 240 bytes" do
      short = String.duplicate("中", 80)
      assert byte_size(short) == 240
      assert {^short, false} = Projection.truncate_utf8(short, 240)

      long_zh = String.duplicate("中", 90)
      {truncated_zh, true} = Projection.truncate_utf8(long_zh, 240)
      assert String.valid?(truncated_zh)
      assert byte_size(truncated_zh) <= 240
      assert String.ends_with?(truncated_zh, "…")

      family = "👨‍👩‍👧‍👦"
      long_emoji = String.duplicate(family, 20)
      {truncated_emoji, true} = Projection.truncate_utf8(long_emoji, 240)
      assert String.valid?(truncated_emoji)
      assert byte_size(truncated_emoji) <= 240
      assert String.ends_with?(truncated_emoji, "…")

      row = %Case{
        id: UUIDv7.generate(),
        title: "Title",
        conditions: long_zh,
        decision: "Short decision",
        rationale: long_emoji,
        pending_delete_at: DateTime.utc_now()
      }

      summary = Projection.summary(row)

      assert Map.keys(summary) |> Enum.sort() ==
               [
                 :conditions,
                 :decision,
                 :id,
                 :pending_delete,
                 :rationale,
                 :title,
                 :truncated_fields
               ]

      assert summary.pending_delete == true
      assert summary.truncated_fields == ["conditions", "rationale"]
    end
  end
end
