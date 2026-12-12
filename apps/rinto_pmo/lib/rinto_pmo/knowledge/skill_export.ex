defmodule RintoPMO.Knowledge.SkillExport do
  @moduledoc false

  alias RintoPMO.Knowledge.SkillFiles

  require Record

  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @zip_time {{1980, 1, 1}, {0, 0, 0}}
  @filename "SKILL.md"

  # Only emit letter-led words/prose with a small punctuation set and internal
  # ASCII spaces as plain YAML. This rules out indicators, comments, mapping
  # separators, whitespace folding, and numeric/date forms by construction.
  # The letters-only null and boolean spellings (including YAML 1.1) still
  # need quotes; everything outside this subset uses the same escaped form.
  @plain ~r/\A\p{L}(?:[\p{L}\p{M}\p{N}_. -]*[\p{L}\p{M}\p{N}_.-])?\z/u
  @implicit_words ~r/\A(?:null|y|yes|n|no|on|off|true|false)\z/i

  def render(skill, "markdown") do
    {:ok, %{format: "markdown", filename: @filename, content: markdown(skill)}}
  end

  def render(skill, "archive") do
    with {:ok, files} <- SkillFiles.validate_for_export(Map.get(skill, :files, [])) do
      entries = [entry(@filename, markdown(skill)) | Enum.map(files, &entry(&1.path, &1.content))]
      archive(entries)
    end
  end

  defp entry(path, content) do
    # The two-element memory entry uses the current local time. Set both ZIP
    # metadata and storage method explicitly, and never touch the filesystem.
    info =
      file_info(
        type: :regular,
        size: byte_size(content),
        mode: 0o100644,
        mtime: @zip_time,
        atime: @zip_time,
        ctime: @zip_time,
        uid: 0,
        gid: 0
      )

    {String.to_charlist(path), content, info}
  end

  defp archive(entries) do
    case :zip.create(~c"skill.zip", entries, [
           :memory,
           {:uncompress, :all},
           {:extra, []}
         ]) do
      {:ok, {filename, archive}} ->
        {:ok,
         %{
           format: "archive",
           filename: to_string(filename),
           content_base64: Base.encode64(archive)
         }}

      {:error, _reason} ->
        {:error, :internal_server_error}
    end
  end

  defp markdown(%{name: name, summary: summary, body: body}) do
    IO.iodata_to_binary([
      "---\nname: ",
      scalar(name),
      "\ndescription: ",
      scalar(summary),
      "\n---\n",
      body
    ])
  end

  # Migrated revisions may still have a NULL summary. An actual string "null"
  # is quoted by the same rules as all other YAML-lookalike strings.
  defp scalar(nil), do: "null"

  defp scalar(text) do
    if Regex.match?(@plain, text) and not Regex.match?(@implicit_words, text) do
      text
    else
      ["\"", for(<<cp::utf8 <- text>>, do: escape(cp)), "\""]
    end
  end

  defp escape(?"), do: "\\\""
  defp escape(?\\), do: "\\\\"
  defp escape(?\n), do: "\\n"
  defp escape(?\r), do: "\\r"
  defp escape(?\t), do: "\\t"

  defp escape(cp) do
    if escaped_codepoint?(cp) do
      ["\\u", cp |> Integer.to_string(16) |> String.pad_leading(4, "0")]
    else
      <<cp::utf8>>
    end
  end

  defp escaped_codepoint?(cp),
    do: cp <= 0x1F or cp in 0x7F..0x9F or cp in [0x2028, 0x2029, 0xFEFF, 0xFFFE, 0xFFFF]
end
