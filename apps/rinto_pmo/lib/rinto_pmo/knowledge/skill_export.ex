defmodule RintoPMO.Knowledge.SkillExport do
  @moduledoc false

  require Record

  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @zip_time {{1980, 1, 1}, {0, 0, 0}}
  @filename "SKILL.md"

  # Plain block scalars must not be mistaken for YAML syntax or implicitly
  # typed as a null, boolean, number, or timestamp (including YAML 1.1 readers).
  @syntax ~r/\A(?:[ !"#%&'*,>\[\]{}|@`]|[-?:](?: |\z)|=\z)| \z|:(?: |\z)| #/u
  @typed ~r/
    \A(?:
      null|~|y|yes|n|no|on|off|true|false
      |[-+]?(?:
        \.(?:inf|nan)
        |0(?:x[0-9a-f_]+|o[0-7_]+|b[01_]+)
        |(?:[0-9][0-9_]*(?:\.[0-9_]*)?|\.[0-9_]+)(?:e[-+]?[0-9]+)?
        |[0-9][0-9_]*(?::[0-5]?[0-9])+(?:\.[0-9_]*)?
      )
      |[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}(?:[Tt ].*)?
    )\z
  /iux

  def render(skill, "markdown") do
    {:ok, %{format: "markdown", filename: @filename, content: markdown(skill)}}
  end

  def render(skill, "archive") do
    content = markdown(skill)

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

    # OTP 29.0.4 accepts both three-element orders; use the public type spec's order.
    case :zip.create(~c"skill.zip", [{String.to_charlist(@filename), content, info}], [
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
  defp scalar(""), do: "\"\""

  defp scalar(text) do
    if Regex.match?(@syntax, text) or Regex.match?(@typed, text) or needs_escaping?(text) do
      ["\"", for(<<cp::utf8 <- text>>, do: escape(cp)), "\""]
    else
      text
    end
  end

  defp needs_escaping?(text) do
    Enum.any?(String.to_charlist(text), &(&1 in [?", ?', ?\\] or escaped_codepoint?(&1)))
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
