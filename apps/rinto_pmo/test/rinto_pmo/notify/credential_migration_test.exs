defmodule RintoPMO.Notify.CredentialMigrationTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.Notify.{Bot, CredentialMigration, Registration}

  @legacy_key :binary.copy(<<7>>, 32)
  @secret "fixture-bot-credential"
  @device "fixture-device-code"

  @tag :tmp_dir
  test "authenticates legacy bytes, preserves records, and re-encrypts in the old format", %{
    tmp_dir: dir
  } do
    path = write_key(dir, @legacy_key)
    bot = legacy_bot()
    session = legacy_session()
    counts = %{bots: 1, registrations: 1}

    assert {:ok, ^counts} = CredentialMigration.run(:to_plaintext, path)
    assert Repo.get!(Bot, bot.id) == %{bot | secret: @secret, secret_plaintext: true}

    assert Repo.get!(Registration, session.id) ==
             %{session | device_code: @device, device_code_plaintext: true}

    assert {:ok, %{bots: 0, registrations: 0}} = CredentialMigration.run(:to_plaintext, nil)
    assert {:ok, ^counts} = CredentialMigration.run(:to_legacy, path)
    assert {:ok, %{bots: 0, registrations: 0}} = CredentialMigration.run(:to_legacy, nil)

    restored_bot = Repo.get!(Bot, bot.id)
    restored_session = Repo.get!(Registration, session.id)
    refute restored_bot.secret_plaintext
    refute restored_session.device_code_plaintext
    assert legacy_open(restored_bot.secret, bot.app_id) == @secret
    assert legacy_open(restored_session.device_code, "device_code") == @device
    assert %{restored_bot | secret: bot.secret} == bot
    assert %{restored_session | device_code: session.device_code} == session
  end

  @tag :tmp_dir
  test "missing or wrong key and a bad device code never overwrite legacy data", %{tmp_dir: dir} do
    bot = legacy_bot()
    # Encrypted correctly, but for a different purpose. Failure follows bot conversion.
    session = legacy_session("different-purpose")
    assert {:error, :legacy_key_unavailable} = CredentialMigration.run(:to_plaintext, nil)

    wrong = write_key(dir, :binary.copy(<<8>>, 32))
    assert {:error, :invalid_legacy_credential} = CredentialMigration.run(:to_plaintext, wrong)
    assert Repo.get!(Bot, bot.id) == bot
    assert Repo.get!(Registration, session.id) == session

    path = write_key(dir, @legacy_key)
    assert {:error, :invalid_legacy_credential} = CredentialMigration.run(:to_plaintext, path)
    assert Repo.get!(Bot, bot.id) == bot
    assert Repo.get!(Registration, session.id) == session
  end

  test "an empty database needs no key" do
    assert {:ok, %{bots: 0, registrations: 0}} = CredentialMigration.run(:to_plaintext, nil)
  end

  defp legacy_bot do
    app_id = "cli_legacy"

    Repo.insert!(%Bot{
      name: "Legacy",
      brand: "feishu",
      app_id: app_id,
      state: "ready",
      open_id: "ou_legacy",
      binding_version: 4,
      tenant_key: "legacy_tenant",
      secret: legacy_seal(@secret, app_id)
    })
  end

  defp legacy_session(purpose \\ "device_code") do
    now = DateTime.utc_now()

    Repo.insert!(%Registration{
      name: "Pending",
      state: "pending",
      brand: "feishu",
      device_code: legacy_seal(@device, purpose),
      verification_url: "https://accounts.feishu.cn/page/launcher?user_code=fake",
      poll_after: DateTime.add(now, 5),
      expires_at: DateTime.add(now, 60),
      interval: 5
    })
  end

  defp write_key(dir, key) do
    path = Path.join(dir, "legacy.key")
    File.write!(path, Base.encode64(key))
    File.chmod!(path, 0o600)
    path
  end

  defp legacy_seal(value, purpose) do
    iv = :crypto.strong_rand_bytes(12)
    aad = "rinto-pmo/notify/v1/" <> purpose

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, @legacy_key, iv, value, aad, 16, true)

    iv <> tag <> ciphertext
  end

  defp legacy_open(<<iv::binary-12, tag::binary-16, ciphertext::binary>>, purpose) do
    aad = "rinto-pmo/notify/v1/" <> purpose
    :crypto.crypto_one_time_aead(:aes_256_gcm, @legacy_key, iv, ciphertext, aad, tag, false)
  end
end
