defmodule RintoPMO.Attachments.DirectUpload do
  @moduledoc false

  @type failure :: atom() | {:unsupported_capability, atom()}
  @type inspected :: %{size: pos_integer(), content_type: String.t(), identity: term()}

  @callback prepare_upload(String.t(), String.t(), pos_integer(), DateTime.t(), DateTime.t()) ::
              {:ok, RintoPMO.Attachments.upload_grant()} | {:error, failure()}

  @callback inspect_upload(String.t()) :: {:ok, inspected()} | {:error, failure()}

  # Only create the destination from the inspected version of the staging
  # object. Success on retry must also prove the existing copy matches it.
  @callback promote(String.t(), inspected()) :: :ok | {:error, failure()}
end
