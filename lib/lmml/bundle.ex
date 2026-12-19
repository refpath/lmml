defmodule Lmml.Bundle do
  @moduledoc """
  A loaded `lmml` entity, regardless of which of the two on-disk forms it
  came from:

    - `.lmml` -- a bare, self-contained Markdown-superset text file. There
      is nowhere for an external reference to point to, so every embed it
      mentions must be inline.
    - `.lmmlz` -- a zip archive whose canonical narrative entry is named
      by stripping the trailing `z` from the archive's own filename
      (`foo.lmmlz` contains `foo.lmml`), plus whatever other entries its
      `@name.ext` references point at.

  `open/2` detects which form a file is by sniffing its content (the zip
  local-file-header magic bytes), not by trusting its extension, and
  either way returns a `Bundle` exposing the exact same API: `narrative/1`,
  `embeds/1`, `embed/2`, `entries/1`. `load/3` does the same for bytes
  already in memory, which is how a host that receives an archive over
  the network (rather than from its own disk) opens it.

  ## Opening untrusted archives

  A zip archive is untrusted input. Before any entry is inflated, `load/3`
  reads the archive's central directory and rejects it when:

    - an entry name could escape the bundle root or is ambiguous -- see
      `validate_entry_names/1`;
    - two entries would collide once names are Unicode-normalized and
      case-folded (`{:duplicate_entry, name}`);
    - an entry is not a regular file -- a directory, symlink or device
      entry (`{:non_regular_entry, name}`);
    - the declared sizes, entry count, name lengths or compression ratios
      exceed the `Lmml.Archive.Policy` in effect (`:policy` option,
      default `Lmml.Archive.Policy.default/0`).

  Actual sizes are checked after inflation. This check does not cap peak
  memory during decompression.

  Nothing in this module ever dereferences a URI or reads a file other
  than the one path handed to `open/2`: an external reference resolves
  against the archive's own entries or not at all.
  """

  alias Lmml.Archive.Policy
  alias Lmml.Archive.UnixTypes
  alias Lmml.Document
  alias Lmml.Embed
  alias Lmml.Manifest
  alias Lmml.Settings

  require Record

  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @enforce_keys [:kind, :name, :narrative, :document, :entries]
  defstruct [:kind, :name, :narrative, :document, :entries]

  @typedoc "Which on-disk form this bundle was loaded from (or is destined for)."
  @type kind :: :text | :zip

  @type t :: %__MODULE__{
          kind: kind(),
          name: String.t(),
          narrative: binary(),
          document: Document.t(),
          entries: %{optional(String.t()) => binary()}
        }

  # Zip archive magic bytes: local file header ("PK\x03\x04"), empty archive
  # end-of-central-directory ("PK\x05\x06"), and spanned archive ("PK\x07\x08").
  @zip_magics [
    <<0x50, 0x4B, 0x03, 0x04>>,
    <<0x50, 0x4B, 0x05, 0x06>>,
    <<0x50, 0x4B, 0x07, 0x08>>
  ]

  @reserved_settings_names ["settings.yaml", "settings.yml", "settings.json"]

  @typedoc "Options accepted by `open/2` and `load/3`."
  @type load_opts :: [policy: Policy.t() | keyword(), validate: boolean()]

  # Every archive `to_binary/2` produces carries this timestamp on every
  # entry (the earliest instant the zip format can represent), so the same
  # bundle always yields the same bytes and a digest over the archive is
  # meaningful. Real modification times belong in a manifest, not in
  # container metadata a reader cannot verify.
  @fixed_mtime {{1980, 1, 1}, {0, 0, 0}}

  # ---------------------------------------------------------------------
  # Opening from disk
  # ---------------------------------------------------------------------

  @doc """
  Opens a `lmml` entity from disk, auto-detecting whether `path` is a bare
  text narrative or a zip archive by sniffing its content.

  Validates the resulting bundle by default (`validate: true`), rejecting any
  non-100%-valid LMML input with `{:error, {:invalid_bundle, issues}}` or a
  more specific parse/container error. Pass `validate: false` only when
  explicitly inspecting or diagnosing a malformed bundle.
  """
  @spec open(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(path, opts \\ [])

  def open(path, opts) when is_binary(path) and is_list(opts) do
    with {:ok, content} <- File.read(path), do: load(path, content, opts)
  end

  def open(_invalid, _opts), do: {:error, :invalid_input}

  @doc "Same as `open/2`, but raises on failure."
  @spec open!(Path.t(), keyword()) :: t()
  def open!(path, opts \\ []) do
    case open(path, opts) do
      {:ok, bundle} -> bundle
      {:error, reason} -> raise "Failed to open lmml bundle at #{path}: #{inspect(reason)}"
    end
  end

  @doc """
  Read a bundle from memory using the same options as `open/2`.
  The name determines the expected narrative entry. Diagnostic reads with
  `validate: false` still apply all archive admission checks.
  """
  @spec load(String.t(), binary(), load_opts()) :: {:ok, t()} | {:error, term()}
  def load(name, content, opts \\ [])

  def load(name, content, opts) when is_binary(name) and is_binary(content) and is_list(opts) do
    with {:ok, bundle} <- decode_content(name, content, opts) do
      maybe_validate(bundle, Keyword.get(opts, :validate, true))
    end
  end

  def load(_, _, _), do: {:error, :invalid_input}

  defp decode_content(path, content, opts) do
    name = path |> Path.basename() |> narrative_name_for()

    cond do
      zip_content?(content) ->
        open_zip(name, content, Policy.new(Keyword.get(opts, :policy, [])))

      String.ends_with?(String.downcase(path), ".lmmlz") ->
        {:error, {:invalid_zip, :not_a_zip_archive}}

      true ->
        open_text(name, content)
    end
  end

  @spec zip_content?(binary()) :: boolean()
  defp zip_content?(<<magic::binary-size(4), _rest::binary>>), do: magic in @zip_magics
  defp zip_content?(_content), do: false

  defp open_text(name, content) do
    with {:ok, document} <- Document.parse(content, validate: false) do
      {:ok,
       %__MODULE__{kind: :text, name: name, narrative: content, document: document, entries: %{}}}
    end
  end

  defp open_zip(name, content, policy) do
    with {:ok, table} <- read_table(content),
         :ok <- validate_table(table, content, policy),
         {:ok, raw_entries} <- unzip(content),
         :ok <- validate_sizes(raw_entries, table),
         {:ok, narrative} <- fetch_narrative(raw_entries, name),
         {:ok, document} <- Document.parse(narrative, validate: false) do
      entries = Map.delete(raw_entries, name)

      {:ok,
       %__MODULE__{
         kind: :zip,
         name: name,
         narrative: narrative,
         document: document,
         entries: entries
       }}
    end
  end

  # Reads the archive's central directory into `{name, file_info,
  # compressed_size}` triples, keeping only real file entries (`:zip.table/1`
  # also yields a leading `{:zip_comment, ...}` tuple).
  defp read_table(content) do
    case :zip.table(content) do
      {:ok, table} ->
        {:ok,
         for {:zip_file, name, info, _comment, _offset, compressed_size} <- table do
           {to_string(name), info, compressed_size}
         end}

      {:error, reason} ->
        {:error, {:invalid_zip, reason}}
    end
  end

  # Every check here runs against the central directory alone, *before*
  # `:zip.unzip/2` inflates a single entry: name safety, duplicate and
  # non-regular entries, then the resource policy.
  defp validate_table(table, content, policy) do
    names = Enum.map(table, fn {name, _info, _csize} -> name end)

    with :ok <- validate_entry_names(names),
         :ok <- validate_regular(table),
         :ok <- UnixTypes.check(content, table) do
      Policy.check_table(policy, Enum.map(table, &table_entry/1))
    end
  end

  defp validate_regular(table) do
    case Enum.find(table, fn {_name, info, _csize} -> file_info(info, :type) != :regular end) do
      nil -> :ok
      {name, _info, _csize} -> {:error, {:non_regular_entry, name}}
    end
  end

  defp table_entry({name, info, compressed_size}) do
    %{name: name, size: file_info(info, :size), compressed_size: compressed_size}
  end

  defp unzip(content) do
    case :zip.unzip(content, [:memory]) do
      {:ok, files} ->
        {:ok, Map.new(files, fn {filename, data} -> {to_string(filename), data} end)}

      {:error, reason} ->
        {:error, {:invalid_zip, reason}}
    end
  end

  # The directory's declared sizes are what the policy was checked against;
  # an entry that inflates to a different size lied, and is rejected so a
  # forged header cannot smuggle more bytes past the limit than declared.
  defp validate_sizes(entries, table) do
    Enum.reduce_while(table, :ok, fn {name, info, _csize}, :ok ->
      case Map.fetch(entries, name) do
        {:ok, data} when byte_size(data) == file_info(info, :size) -> {:cont, :ok}
        _mismatch_or_missing -> {:halt, {:error, {:size_mismatch, name}}}
      end
    end)
  end

  defp fetch_narrative(entries, name) do
    case Map.fetch(entries, name) do
      {:ok, narrative} -> {:ok, narrative}
      :error -> {:error, {:missing_narrative_entry, name}}
    end
  end

  # ---------------------------------------------------------------------
  # Building in memory
  # ---------------------------------------------------------------------

  @doc """
  Builds a bare-text bundle directly from narrative text, without touching
  disk. `name` is normalized to always end in `.lmml` (the logical
  narrative name is the same regardless of file form).

  Validates the resulting bundle by default (`validate: true`). Pass
  `validate: false` only when explicitly constructing a bundle for
  validation/diagnostic inspection.
  """
  @spec new_text(String.t(), binary(), keyword()) :: {:ok, t()} | {:error, term()}
  def new_text(name, narrative, opts \\ [])

  def new_text(name, narrative, opts)
      when is_binary(name) and is_binary(narrative) and is_list(opts) do
    validate? = Keyword.get(opts, :validate, true)
    normalized = narrative_name_for(name)

    with :ok <- validate_bundle_name(name, normalized),
         {:ok, document} <- Document.parse(narrative, validate: false) do
      bundle = %__MODULE__{
        kind: :text,
        name: normalized,
        narrative: narrative,
        document: document,
        entries: %{}
      }

      maybe_validate(bundle, validate?)
    end
  end

  def new_text(_name, _narrative, _opts), do: {:error, :invalid_input}

  @doc """
  Builds a zip-backed bundle directly from narrative text plus a map of
  external entries (`%{"image.png" => <<bytes>>}`), without touching disk.
  Every entry name is path-safety validated the same way `open/1` validates
  entries read from a real archive.

  Validates the resulting bundle by default (`validate: true`). Pass
  `validate: false` only when explicitly constructing a bundle for
  validation/diagnostic inspection.
  """
  @spec new_zip(String.t(), binary(), %{optional(String.t()) => binary()}, keyword()) ::
          {:ok, t()} | {:error, term()}
  def new_zip(name, narrative, entries \\ %{}, opts \\ [])

  def new_zip(name, narrative, entries, opts)
      when is_binary(name) and is_binary(narrative) and is_map(entries) and is_list(opts) do
    validate? = Keyword.get(opts, :validate, true)
    normalized = narrative_name_for(name)

    with :ok <- validate_bundle_name(name, normalized),
         :ok <- validate_entries_map(entries),
         :ok <- validate_entry_names(Map.keys(entries)),
         {:ok, document} <- Document.parse(narrative, validate: false) do
      bundle = %__MODULE__{
        kind: :zip,
        name: normalized,
        narrative: narrative,
        document: document,
        entries: entries
      }

      maybe_validate(bundle, validate?)
    end
  end

  def new_zip(_name, _narrative, _entries, _opts), do: {:error, :invalid_input}

  # ---------------------------------------------------------------------
  # Serializing and writing
  # ---------------------------------------------------------------------

  @doc """
  Serializes a `:zip` bundle into the bytes of an `.lmmlz` archive,
  without touching disk.

  The output is deterministic: entries are written in byte order of their
  names and every entry carries the same fixed timestamp, so serializing
  the same bundle twice yields identical bytes and a digest over the
  archive identifies its content. `name` overrides the narrative entry's
  name (normalized like `load/3`'s); it defaults to the bundle's own.

  Returns `{:error, :not_a_zip_bundle}` for a `:text` bundle -- a bare
  narrative's bytes are simply `narrative/1`.
  """
  @spec to_binary(t(), String.t() | nil) :: {:ok, binary()} | {:error, term()}
  def to_binary(bundle, name \\ nil)

  def to_binary(%__MODULE__{kind: :zip} = bundle, name) do
    case validate(bundle) do
      :ok -> serialize(bundle, name || bundle.name)
      {:error, issues} -> {:error, {:invalid_bundle, issues}}
    end
  end

  def to_binary(%__MODULE__{kind: :text}, _name), do: {:error, :not_a_zip_bundle}

  defp serialize(%__MODULE__{narrative: narrative, entries: entries}, name) do
    normalized = narrative_name_for(name)

    with :ok <- validate_bundle_name(name, normalized),
         :ok <- validate_entry_names([normalized | Map.keys(entries)]) do
      create_zip(normalized, narrative, entries)
    end
  end

  defp create_zip(narrative_name, narrative, entries) do
    file_entries =
      [{narrative_name, narrative} | Map.to_list(entries)]
      |> Enum.sort_by(fn {entry_name, _data} -> entry_name end)
      |> Enum.map(fn {entry_name, data} ->
        {String.to_charlist(entry_name), data, fixed_file_info(byte_size(data))}
      end)

    # Do not let host time-zone conversions, uid/gid fields or OTP's list
    # of already-compressed extensions influence the serialized archive.
    options = [:memory, {:compress, :all}, {:uncompress, []}, {:extra, []}]

    case :zip.create(String.to_charlist(narrative_name <> "z"), file_entries, options) do
      {:ok, {_name, binary}} -> {:ok, binary}
      {:error, reason} -> {:error, {:zip_create_failed, reason}}
    end
  end

  defp fixed_file_info(size) do
    file_info(
      size: size,
      type: :regular,
      access: :read_write,
      atime: @fixed_mtime,
      mtime: @fixed_mtime,
      ctime: @fixed_mtime,
      mode: 0o644,
      links: 1,
      major_device: 0,
      minor_device: 0,
      inode: 0,
      uid: 0,
      gid: 0
    )
  end

  @doc """
  Persists a bundle to disk in its *current* form (text stays text, zip
  stays zip) -- this does not convert between forms; see `Lmml.Pack` for
  that. For a `:zip` bundle, the internal narrative entry name is always
  freshly derived from `path`'s own basename (not from whatever name the
  bundle was constructed/opened with), so whatever you write is always
  internally self-consistent with its own filename.

  Validates the bundle before writing (unless `validate: false` is passed) so
  malformed bundles are never persisted to disk by accident.
  """
  @spec write!(t(), Path.t(), keyword()) :: :ok
  def write!(bundle, path, opts \\ [])

  def write!(%__MODULE__{kind: :text, narrative: narrative} = bundle, path, opts) do
    ensure_writable!(bundle, opts)
    File.write!(path, narrative)
  end

  def write!(%__MODULE__{kind: :zip} = bundle, path, opts) do
    ensure_writable!(bundle, opts)

    case serialize(bundle, Path.basename(path)) do
      {:ok, bytes} -> File.write!(path, bytes)
      {:error, reason} -> raise "Failed to write .lmmlz archive to #{path}: #{inspect(reason)}"
    end
  end

  defp ensure_writable!(bundle, opts) do
    if Keyword.get(opts, :validate, true) do
      case validate(bundle) do
        :ok -> :ok
        {:error, issues} -> raise "Refusing to write invalid lmml bundle: #{inspect(issues)}"
      end
    end
  end

  # ---------------------------------------------------------------------
  # Uniform accessors
  # ---------------------------------------------------------------------

  @doc "The bundle's own logical name (always ending in `.lmml`, regardless of bundle kind)."
  @spec name(t()) :: String.t()
  def name(%__MODULE__{name: name}), do: name

  @doc "The bundle's raw narrative text."
  @spec narrative(t()) :: binary()
  def narrative(%__MODULE__{narrative: narrative}), do: narrative

  @doc "Every embed mentioned in the narrative (see `Lmml.Document`'s `embeds` field)."
  @spec embeds(t()) :: [Embed.t()]
  def embeds(%__MODULE__{document: document}), do: document.embeds

  @doc "Names of the zip entries this bundle carries, excluding the narrative itself. Always `[]` for a `:text` bundle."
  @spec entries(t()) :: [String.t()]
  def entries(%__MODULE__{entries: entries}), do: Map.keys(entries)

  @doc "True for a bundle backed by a bare text narrative (no external files possible)."
  @spec text?(t()) :: boolean()
  def text?(%__MODULE__{kind: :text}), do: true
  def text?(%__MODULE__{}), do: false

  @doc "True for a bundle backed by a zip archive."
  @spec zip?(t()) :: boolean()
  def zip?(%__MODULE__{kind: :zip}), do: true
  def zip?(%__MODULE__{}), do: false

  @doc """
  Resolves a named embed's actual content: inline embeds return their
  own captured text directly (working for any bundle kind); external
  references are looked up among the zip's entries, which only exists
  for a `:zip` bundle.
  """
  @spec embed(t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def embed(%__MODULE__{document: document} = bundle, name) do
    with {:ok, embed} <- Document.embed(document, name) do
      resolve(bundle, embed)
    end
  end

  defp resolve(_bundle, %Embed{content: {:inline, content}}), do: {:ok, content}

  defp resolve(%__MODULE__{kind: :text}, %Embed{content: {:external, entry_name}}) do
    {:error, {:unresolvable_reference, entry_name}}
  end

  defp resolve(%__MODULE__{kind: :zip, entries: entries}, %Embed{content: {:external, entry_name}}) do
    with :ok <- validate_entry_names([entry_name]) do
      case Map.fetch(entries, entry_name) do
        {:ok, data} -> {:ok, data}
        :error -> {:error, {:missing_entry, entry_name}}
      end
    end
  end

  # ---------------------------------------------------------------------
  # Cross-bundle validation
  # ---------------------------------------------------------------------

  @typedoc "A single issue found by `validate/1`."
  @type validation_issue ::
          {:missing_reference, String.t()}
          | {:orphaned_entry, String.t()}
          | {:malformed_embed_name, String.t()}
          | {:conflicting_embed, String.t()}
          | {:reserved_narrative_entry, String.t()}
          | {:invalid_narrative, term()}
          | {:invalid_manifest, term()}
          | {:invalid_settings, {String.t(), term()}}

  @doc """
  Cross-checks a bundle's narrative, entries, embed names, and reserved
  metadata embeds (`manifest.json`, `settings.yaml`/`.yml`/`.json`) for
  100% LMML conformance. Every issue found is returned at once, rather than
  stopping at the first:

    - `{:invalid_narrative, reason}` -- the narrative text itself is not
      syntactically valid LMML (e.g. invalid UTF-8 or unclosed `@@@` fence).
    - `{:missing_reference, name}` -- an `@name.ext` reference has no
      matching zip entry. For a `:text` bundle this fires for *every*
      external reference, since a bare `.lmml` has no entries at all to
      resolve one against.
    - `{:orphaned_entry, name}` -- a zip entry that no external embed in the
      narrative actually mentions.
    - `{:malformed_embed_name, name}` -- an embed or entry name that fails
      `Lmml.Embed.valid_name?/1`.
    - `{:conflicting_embed, name}` -- two or more embeds share a name but
      disagree on content (including disagreeing on inline-vs-external), or
      an inline embed shares a name with a zip entry.
    - `{:reserved_narrative_entry, name}` -- an embed or entry collides with
      the bundle's own canonical narrative entry name.
    - `{:invalid_manifest, reason}` -- a `manifest.json` embed is present but
      does not decode to a valid JSON object.
    - `{:invalid_settings, {name, reason}}` -- a `settings.yaml`/`.yml`/`.json`
      embed is present but fails decoding.

  Returns `:ok` when none of the above apply.
  """
  @spec validate(t()) :: :ok | {:error, [validation_issue()]}
  def validate(%__MODULE__{} = bundle) do
    issues =
      narrative_issues(bundle) ++
        missing_reference_issues(bundle) ++
        orphaned_entry_issues(bundle) ++
        malformed_name_issues(bundle) ++
        conflicting_embed_issues(bundle) ++
        reserved_narrative_entry_issues(bundle) ++
        reserved_metadata_issues(bundle)

    if issues == [], do: :ok, else: {:error, issues}
  end

  def validate(_invalid), do: {:error, [{:invalid_narrative, :invalid_input}]}

  defp maybe_validate(bundle, false), do: {:ok, bundle}

  defp maybe_validate(bundle, true) do
    case validate(bundle) do
      :ok -> {:ok, bundle}
      {:error, issues} -> {:error, {:invalid_bundle, issues}}
    end
  end

  defp narrative_issues(%__MODULE__{narrative: narrative}) do
    case Document.parse(narrative, validate: false) do
      {:ok, _doc} -> []
      {:error, reason} -> [{:invalid_narrative, reason}]
    end
  end

  defp missing_reference_issues(%__MODULE__{document: document, entries: entries}) do
    document
    |> Document.external_embeds()
    |> Enum.uniq_by(& &1.name)
    |> Enum.reject(fn %Embed{content: {:external, entry_name}} ->
      Map.has_key?(entries, entry_name)
    end)
    |> Enum.map(fn %Embed{name: name} -> {:missing_reference, name} end)
  end

  defp orphaned_entry_issues(%__MODULE__{document: document, entries: entries}) do
    referenced =
      document
      |> Document.external_embeds()
      |> MapSet.new(fn %Embed{content: {:external, entry_name}} -> entry_name end)

    entries
    |> Map.keys()
    |> Enum.reject(&(&1 == Manifest.name() or MapSet.member?(referenced, &1)))
    |> Enum.map(&{:orphaned_entry, &1})
  end

  defp malformed_name_issues(%__MODULE__{document: document, entries: entries}) do
    names = Enum.uniq(Document.embed_names(document) ++ Map.keys(entries))

    names
    |> Enum.reject(&Embed.valid_name?/1)
    |> Enum.map(&{:malformed_embed_name, &1})
  end

  defp conflicting_embed_issues(%__MODULE__{document: document, entries: entries}) do
    in_narrative_conflicts =
      document.embeds
      |> Enum.group_by(& &1.name, & &1.content)
      |> Enum.filter(fn {_name, contents} -> contents |> Enum.uniq() |> length() > 1 end)
      |> Enum.map(fn {name, _contents} -> name end)

    inline_vs_entry_conflicts =
      document
      |> Document.inline_embeds()
      |> Enum.map(& &1.name)
      |> Enum.filter(&Map.has_key?(entries, &1))

    (in_narrative_conflicts ++ inline_vs_entry_conflicts)
    |> Enum.uniq()
    |> Enum.map(&{:conflicting_embed, &1})
  end

  defp reserved_narrative_entry_issues(%__MODULE__{
         name: name,
         document: document,
         entries: entries
       }) do
    names = Enum.uniq(Document.embed_names(document) ++ Map.keys(entries))

    if name in names do
      [{:reserved_narrative_entry, name}]
    else
      []
    end
  end

  defp reserved_metadata_issues(%__MODULE__{} = bundle) do
    manifest_issue =
      case Manifest.load_raw(bundle) do
        {:ok, _} -> []
        {:error, {:invalid_manifest, reason}} -> [{:invalid_manifest, reason}]
        # Resolution errors (e.g. missing_reference) are already reported above.
        {:error, _other} -> []
      end

    settings_issues =
      Enum.flat_map(@reserved_settings_names, fn settings_name ->
        case Settings.load_raw(bundle, settings_name) do
          {:ok, _} -> []
          {:error, {:invalid_settings, reason}} -> [{:invalid_settings, {settings_name, reason}}]
          {:error, _other} -> []
        end
      end)

    manifest_issue ++ settings_issues
  end

  # ---------------------------------------------------------------------
  # Naming & path safety
  # ---------------------------------------------------------------------

  defp validate_bundle_name("", _normalized), do: {:error, {:malformed_bundle_name, ""}}

  defp validate_bundle_name(raw_name, normalized) do
    if Embed.valid_name?(normalized) do
      :ok
    else
      {:error, {:malformed_bundle_name, raw_name}}
    end
  end

  defp validate_entries_map(entries) do
    valid? = Enum.all?(entries, fn {k, v} -> is_binary(k) and is_binary(v) end)
    if valid?, do: :ok, else: {:error, :invalid_input}
  end

  # `foo.lmmlz` -> `foo.lmml` (strip exactly one trailing `z`); any other
  # basename (including one that's already `.lmml`, or has no recognized
  # lmml extension at all) is used as-is unless it lacks a `.lmml` suffix
  # entirely, in which case one is appended -- the logical narrative name
  # is always `<basename>.lmml`.
  @spec narrative_name_for(String.t()) :: String.t()
  defp narrative_name_for(basename) do
    cond do
      String.ends_with?(basename, ".lmmlz") -> String.trim_trailing(basename, "z")
      String.ends_with?(basename, ".lmml") -> basename
      true -> basename <> ".lmml"
    end
  end

  @doc """
  Validates that none of `names` could escape the bundle root or violate
  `Lmml.Embed.valid_name?/1`: no absolute paths, no `..` path segments, no
  backslashes, no whitespace or control characters. Used both when opening a
  zip archive (every entry it contains) and when resolving a single reference
  at read time.
  """
  @spec validate_entry_names([String.t()]) ::
          :ok | {:error, {:unsafe_entry | :ambiguous_entry_name | :duplicate_entry, String.t()}}
  def validate_entry_names(names) do
    with :ok <- each_name_valid(names) do
      duplicates(names)
    end
  end

  defp each_name_valid(names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      cond do
        not is_binary(name) -> {:halt, {:error, {:unsafe_entry, name}}}
        not unambiguous_entry_name?(name) -> {:halt, {:error, {:ambiguous_entry_name, name}}}
        not Embed.valid_name?(name) -> {:halt, {:error, {:unsafe_entry, name}}}
        true -> {:cont, :ok}
      end
    end)
  end

  defp duplicates(names) do
    names
    |> Enum.reduce_while(MapSet.new(), fn name, seen ->
      folded = String.downcase(name)

      if MapSet.member?(seen, folded),
        do: {:halt, {:duplicate, name}},
        else: {:cont, MapSet.put(seen, folded)}
    end)
    |> case do
      {:duplicate, name} -> {:error, {:duplicate_entry, name}}
      _seen -> :ok
    end
  end

  @spec unambiguous_entry_name?(String.t()) :: boolean()
  defp unambiguous_entry_name?(name) do
    String.valid?(name) and
      not control_characters?(name) and
      String.normalize(name, :nfc) == name
  end

  defp control_characters?(name) do
    name
    |> String.to_charlist()
    |> Enum.any?(&(&1 < 0x20 or &1 == 0x7F))
  end
end
