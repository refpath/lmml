defmodule Lmml.BundleTest do
  use ExUnit.Case, async: true

  alias Lmml.Bundle

  setup do
    dir = Path.join(System.tmp_dir!(), "lmml_bundle_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  describe "opening a bare .lmml text file" do
    test "open/1 parses a valid narrative with inline embeds and exposes no entries", %{dir: dir} do
      path = Path.join(dir, "foo.lmml")
      File.write!(path, "Hello.\n\n@@@notes.txt\nworld\n@@@")

      assert {:ok, bundle} = Bundle.open(path)
      assert Bundle.text?(bundle)
      refute Bundle.zip?(bundle)
      assert Bundle.narrative(bundle) == "Hello.\n\n@@@notes.txt\nworld\n@@@"
      assert Bundle.entries(bundle) == []
      assert [%Lmml.Embed{name: "notes.txt"}] = Bundle.embeds(bundle)
    end

    test "open/1 rejects a bare .lmml text file containing an external reference", %{dir: dir} do
      path = Path.join(dir, "foo.lmml")
      File.write!(path, "Hello @image.png here.")

      assert {:error, {:invalid_bundle, [{:missing_reference, "image.png"}]}} = Bundle.open(path)
    end

    test "an external reference is unresolvable in a text-only bundle opened with validate: false",
         %{dir: dir} do
      path = Path.join(dir, "foo.lmml")
      File.write!(path, "Hello @image.png here.")

      {:ok, bundle} = Bundle.open(path, validate: false)
      assert {:error, {:unresolvable_reference, "image.png"}} = Bundle.embed(bundle, "image.png")
    end

    test "open/1 rejects a bare text file masquerading as .lmmlz", %{dir: dir} do
      path = Path.join(dir, "fake.lmmlz")
      File.write!(path, "Just plain text, not a zip.")

      assert {:error, {:invalid_zip, :not_a_zip_archive}} = Bundle.open(path)
    end

    test "an inline embed resolves regardless of bundle kind", %{dir: dir} do
      path = Path.join(dir, "foo.lmml")
      File.write!(path, "@@@settings.yaml\nkey: value\n@@@")

      {:ok, bundle} = Bundle.open(path)
      assert {:ok, "key: value\n"} = Bundle.embed(bundle, "settings.yaml")
    end
  end

  describe "opening a .lmmlz zip archive" do
    test "the internal narrative entry is named after the archive's own basename minus the trailing z",
         %{dir: dir} do
      path = Path.join(dir, "convo.lmmlz")
      build_zip!(path, "convo.lmml", "See @image.png.", %{"image.png" => "binarydata"})

      assert {:ok, bundle} = Bundle.open(path)
      assert Bundle.zip?(bundle)
      assert Bundle.narrative(bundle) == "See @image.png."
      assert Bundle.entries(bundle) == ["image.png"]
      assert {:ok, "binarydata"} = Bundle.embed(bundle, "image.png")
    end

    test "detection is by content, not extension -- a zip named .lmml still opens as zip", %{
      dir: dir
    } do
      path = Path.join(dir, "weird.lmml")
      build_zip!(path, "weird.lmml", "See @a.png.", %{"a.png" => "data"})

      assert {:ok, bundle} = Bundle.open(path)
      assert Bundle.zip?(bundle)
    end

    test "a missing narrative entry is a clean error, not a crash", %{dir: dir} do
      path = Path.join(dir, "broken.lmmlz")
      build_zip!(path, "not_the_expected_name.lmml", "text", %{})

      assert {:error, {:missing_narrative_entry, "broken.lmml"}} = Bundle.open(path)
    end

    test "a path-traversal entry is rejected up front, before any extraction", %{dir: dir} do
      path = Path.join(dir, "evil.lmmlz")
      build_zip!(path, "evil.lmml", "text", %{"../../etc/passwd" => "nope"})

      # `open/1` inspects the archive's central-directory table *before*
      # extracting anything (see `Lmml.Bundle`'s `validate_zip_table/1`), so
      # a traversal entry is rejected with a clean error rather than being
      # silently collapsed to a bare basename by `:zip.unzip/2` (which would
      # otherwise log a side-channel warning the caller never sees).
      #
      # Note: an *absolute* path (leading `/`) can't reach this check through
      # a normally-created archive -- OTP's own `:zip.create` rewrites such a
      # name to a bare relative path at write time -- so only the `..`
      # traversal form is the realistic hostile input here.
      assert {:error, {:unsafe_entry, "../../etc/passwd"}} = Bundle.open(path)
    end
  end

  describe "new_text/2 and new_zip/3 in-memory constructors" do
    test "new_text/2 normalizes the name to end in .lmml" do
      {:ok, bundle} = Bundle.new_text("foo", "hello")
      assert bundle.name == "foo.lmml"
      assert Bundle.text?(bundle)
    end

    test "new_zip/3 builds a resolvable zip-backed bundle with no disk I/O" do
      {:ok, bundle} = Bundle.new_zip("convo", "See @a.png.", %{"a.png" => "bytes"})
      assert bundle.name == "convo.lmml"
      assert {:ok, "bytes"} = Bundle.embed(bundle, "a.png")
    end

    test "new_zip/3 rejects unsafe entry names up front" do
      assert {:error, {:unsafe_entry, "/etc/passwd"}} =
               Bundle.new_zip("convo", "text", %{"/etc/passwd" => "nope"})
    end
  end

  describe "to_binary/2 deterministic serialization" do
    test "serializing the same bundle twice yields identical bytes" do
      {:ok, bundle} =
        Bundle.new_zip("convo", "See @b.png and @a.png.", %{"b.png" => "bb", "a.png" => "aa"})

      assert {:ok, first} = Bundle.to_binary(bundle)
      assert {:ok, second} = Bundle.to_binary(bundle)
      assert first == second
    end

    test "entry order in the archive is the byte order of names, not insertion order" do
      {:ok, one} =
        Bundle.new_zip("convo", "See @b.png and @a.png.", %{"b.png" => "bb", "a.png" => "aa"})

      {:ok, two} =
        Bundle.new_zip("convo", "See @b.png and @a.png.", %{"a.png" => "aa", "b.png" => "bb"})

      assert Bundle.to_binary(one) == Bundle.to_binary(two)

      {:ok, binary} = Bundle.to_binary(one)
      {:ok, table} = :zip.table(binary)
      names = for {:zip_file, name, _, _, _, _} <- table, do: to_string(name)
      assert names == ["a.png", "b.png", "convo.lmml"]
    end

    test "every entry carries the fixed epoch timestamp rather than the wall clock" do
      {:ok, bundle} = Bundle.new_zip("convo", "See @a.png.", %{"a.png" => "aa"})
      {:ok, binary} = Bundle.to_binary(bundle)
      {:ok, table} = :zip.table(binary)

      for {:zip_file, _name, info, _, _, _} <- table do
        assert elem(info, 5) == {{1980, 1, 1}, {0, 0, 0}}
      end
    end

    test "entry headers omit optional host metadata" do
      {:ok, bundle} = Bundle.new_zip("note", "See @a.png.", %{"a.png" => "payload"})
      {:ok, bytes} = Bundle.to_binary(bundle)
      {:ok, entries} = :zip.table(bytes)

      for {:zip_file, _name, _info, _comment, offset, _size} <- entries do
        assert <<"PK", 3, 4, _fields::binary-size(24), 0::little-16>> =
                 binary_part(bytes, offset, 30)
      end

      {:ok, reopened} = Bundle.load("note.lmmlz", bytes)
      assert {:ok, ^bytes} = Bundle.to_binary(reopened)
    end

    test "the serialized archive loads back to an equal bundle" do
      {:ok, bundle} = Bundle.new_zip("convo", "See @a.png.", %{"a.png" => "aa"})
      {:ok, binary} = Bundle.to_binary(bundle)

      assert {:ok, loaded} = Bundle.load("convo.lmmlz", binary)
      assert Bundle.narrative(loaded) == Bundle.narrative(bundle)
      assert loaded.entries == bundle.entries
    end

    test "a name override renames the narrative entry" do
      {:ok, bundle} = Bundle.new_zip("convo", "text", %{})
      {:ok, binary} = Bundle.to_binary(bundle, "renamed.lmmlz")

      assert {:ok, loaded} = Bundle.load("renamed.lmmlz", binary)
      assert Bundle.name(loaded) == "renamed.lmml"
    end

    test "a text bundle has no archive form" do
      {:ok, bundle} = Bundle.new_text("notes", "hello")
      assert {:error, :not_a_zip_bundle} = Bundle.to_binary(bundle)
    end
  end

  describe "write!/2 round-trips" do
    test "write! produces exactly the bytes to_binary/2 does for the target name", %{dir: dir} do
      {:ok, bundle} = Bundle.new_zip("convo", "See @a.png.", %{"a.png" => "aa"})
      path = Path.join(dir, "out.lmmlz")

      :ok = Bundle.write!(bundle, path)
      assert {:ok, expected} = Bundle.to_binary(bundle, "out.lmmlz")
      assert File.read!(path) == expected
    end

    test "a text bundle writes its narrative back out verbatim", %{dir: dir} do
      {:ok, bundle} = Bundle.new_text("foo", "Hello.\n\n@@@a.txt\nhi\n@@@")
      path = Path.join(dir, "foo.lmml")

      assert :ok = Bundle.write!(bundle, path)
      assert File.read!(path) == "Hello.\n\n@@@a.txt\nhi\n@@@"
    end

    test "write!/2 refuses to persist an invalid bundle", %{dir: dir} do
      {:ok, broken} = Bundle.new_text("foo", "Hello @a.png.", validate: false)
      path = Path.join(dir, "foo.lmml")

      assert_raise RuntimeError, ~r/Refusing to write invalid lmml bundle/, fn ->
        Bundle.write!(broken, path)
      end

      refute File.exists?(path)
    end

    test "a zip bundle round-trips through write! and open, re-deriving the entry name from the target path",
         %{dir: dir} do
      {:ok, bundle} =
        Bundle.new_zip("original-name", "See @a.png and @assets/b.png.", %{
          "a.png" => "bytes",
          "assets/b.png" => "nested bytes"
        })

      path = Path.join(dir, "renamed.lmmlz")

      :ok = Bundle.write!(bundle, path)
      {:ok, reopened} = Bundle.open(path)

      assert reopened.name == "renamed.lmml"
      assert {:ok, "bytes"} = Bundle.embed(reopened, "a.png")
      assert {:ok, "nested bytes"} = Bundle.embed(reopened, "assets/b.png")
    end
  end

  describe "validate/1" do
    test "a well-formed zip bundle with matching references and entries has no issues" do
      {:ok, bundle} = Bundle.new_zip("convo", "See @a.png.", %{"a.png" => "bytes"})
      assert :ok = Bundle.validate(bundle)
    end

    test "a well-formed text bundle with only inline embeds has no issues" do
      {:ok, bundle} = Bundle.new_text("foo", "@@@a.txt\nhello\n@@@")
      assert :ok = Bundle.validate(bundle)
    end

    test "flags an external reference with no matching zip entry" do
      assert {:error, {:invalid_bundle, issues}} =
               Bundle.new_zip("convo", "See @missing.png.", %{})

      assert {:missing_reference, "missing.png"} in issues

      {:ok, bundle} = Bundle.new_zip("convo", "See @missing.png.", %{}, validate: false)
      assert {:error, issues} = Bundle.validate(bundle)
      assert {:missing_reference, "missing.png"} in issues
    end

    test "flags every external reference as missing in a bare text bundle, since it has no entries at all" do
      assert {:error, {:invalid_bundle, issues}} = Bundle.new_text("foo", "See @image.png.")
      assert {:missing_reference, "image.png"} in issues

      {:ok, bundle} = Bundle.new_text("foo", "See @image.png.", validate: false)
      assert {:error, issues} = Bundle.validate(bundle)
      assert {:missing_reference, "image.png"} in issues
    end

    test "flags a zip entry that nothing in the narrative references" do
      assert {:error, {:invalid_bundle, issues}} =
               Bundle.new_zip("convo", "No references here.", %{"orphan.png" => "bytes"})

      assert {:orphaned_entry, "orphan.png"} in issues

      {:ok, bundle} =
        Bundle.new_zip("convo", "No references here.", %{"orphan.png" => "bytes"},
          validate: false
        )

      assert {:error, issues} = Bundle.validate(bundle)
      assert {:orphaned_entry, "orphan.png"} in issues
    end

    test "flags an embed name that could not safely become a zip entry name" do
      {:ok, bundle} = Bundle.new_text("foo", "See @../secret.txt please.", validate: false)

      assert {:error, issues} = Bundle.validate(bundle)
      assert {:malformed_embed_name, "../secret.txt"} in issues
    end

    test "flags two inline embeds that share a name but disagree on content" do
      {:ok, bundle} =
        Bundle.new_text("foo", "@@@a.txt\nhello\n@@@\n\n@@@a.txt\nworld\n@@@", validate: false)

      assert {:error, issues} = Bundle.validate(bundle)
      assert {:conflicting_embed, "a.txt"} in issues
    end

    test "does not flag the same inline embed name repeated with identical content" do
      {:ok, bundle} = Bundle.new_text("foo", "@@@a.txt\nhello\n@@@\n\n@@@a.txt\nhello\n@@@")

      assert :ok = Bundle.validate(bundle)
    end

    test "flags an embed colliding with the bundle's own narrative entry name" do
      assert {:error, {:invalid_bundle, issues}} =
               Bundle.new_text("convo", "@@@convo.lmml\nboom\n@@@")

      assert {:reserved_narrative_entry, "convo.lmml"} in issues
    end

    test "flags malformed manifest.json and settings.yaml reserved embeds" do
      assert {:error, {:invalid_bundle, issues}} =
               Bundle.new_text("convo", "@@@manifest.json\n{bad json\n@@@")

      assert Enum.any?(issues, &match?({:invalid_manifest, _}, &1))

      assert {:error, {:invalid_bundle, issues}} =
               Bundle.new_text("convo", "@@@settings.yaml\ntools:\n  - a\n@@@")

      assert Enum.any?(issues, &match?({:invalid_settings, {"settings.yaml", _}}, &1))
    end

    test "reports every issue at once, not just the first" do
      {:ok, bundle} =
        Bundle.new_zip("convo", "See @missing.png.", %{"orphan.png" => "bytes"}, validate: false)

      assert {:error, issues} = Bundle.validate(bundle)
      assert {:missing_reference, "missing.png"} in issues
      assert {:orphaned_entry, "orphan.png"} in issues
    end

    test "reports all four kinds of issues at once when present in a single bundle" do
      {:ok, bundle} =
        Bundle.new_zip(
          "convo",
          "See @missing.png and @../secret.txt.\n\n@@@a.txt\n1\n@@@\n\n@@@a.txt\n2\n@@@",
          %{"orphan.png" => "bytes"},
          validate: false
        )

      assert {:error, issues} = Bundle.validate(bundle)
      assert {:missing_reference, "missing.png"} in issues
      assert {:orphaned_entry, "orphan.png"} in issues
      assert {:malformed_embed_name, "../secret.txt"} in issues
      assert {:conflicting_embed, "a.txt"} in issues

      kinds = issues |> Enum.map(&elem(&1, 0)) |> MapSet.new()
      assert MapSet.size(kinds) == 4
    end

    test "gracefully rejects non-binary/invalid inputs to open/new_text/new_zip" do
      assert {:error, :invalid_input} = Bundle.open(nil)
      assert {:error, :invalid_input} = Bundle.new_text(123, "hello")
      assert {:error, :invalid_input} = Bundle.new_zip("convo", "hello", %{"a.txt" => 123})
      assert {:error, {:malformed_bundle_name, ""}} = Bundle.new_text("", "hello")
    end
  end

  describe "end-to-end .lmmlz disk round-trip across pack/inline and resolution" do
    test "writes .lmmlz to disk, reopens, resolves, renders, inlines, and re-parses cleanly", %{
      dir: dir
    } do
      path = Path.join(dir, "story.lmmlz")
      doc_data = "Document content\n"
      config_data = "theme: dark\n"

      {:ok, initial} =
        Bundle.new_zip(
          "story",
          "An illustration: @doc.txt\n\n@@@config.yaml\ntheme: dark\n@@@",
          %{"doc.txt" => doc_data}
        )

      assert :ok = Bundle.write!(initial, path)
      assert {:ok, opened} = Bundle.open(path)

      assert {:ok, resolved} = Lmml.resolve(opened)
      parts = Lmml.render(resolved)
      assert length(parts) == 3

      assert {:ok, packed} = Lmml.Pack.pack(opened)
      assert Bundle.zip?(packed)
      assert Map.has_key?(packed.entries, "config.yaml")

      assert {:ok, inlined} = Lmml.Pack.inline(packed)
      assert Bundle.text?(inlined)
      assert {:ok, ^doc_data} = Bundle.embed(inlined, "doc.txt")
      assert {:ok, ^config_data} = Bundle.embed(inlined, "config.yaml")

      inlined_path = Path.join(dir, "story_inlined.lmml")
      assert :ok = Bundle.write!(inlined, inlined_path)
      assert {:ok, reopened_inlined} = Bundle.open(inlined_path)
      assert {:ok, resolved_inlined} = Lmml.resolve(reopened_inlined)
      inlined_rendered = Lmml.render(resolved_inlined)

      assert length(inlined_rendered) == 3
      assert Enum.drop(inlined_rendered, 1) == Enum.drop(parts, 1)
    end
  end

  defp build_zip!(path, narrative_entry_name, narrative_content, other_entries) do
    files =
      [{String.to_charlist(narrative_entry_name), narrative_content}] ++
        Enum.map(other_entries, fn {name, data} -> {String.to_charlist(name), data} end)

    {:ok, _} = :zip.create(String.to_charlist(path), files)
    :ok
  end
end
