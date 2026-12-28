defmodule PostHog.FeatureFlags.FlagRecord do
  @moduledoc false

  # Reads the flag records of a `/flags?v=4` response.
  #
  # A typed record carries one `value` (boolean, string, number, object or null)
  # instead of `enabled` and `variant`, plus a structured reason and rule metadata.
  # A record without `value` comes from a server that does not support `v=4`: its
  # value is `variant`, or `enabled` when there is no variant, and its config
  # version is 1.
  #
  # `read/1` returns the record together with its legacy rendering, a map in the
  # `/flags?v=2` shape. Getters and events read the legacy rendering, so they do not
  # depend on which record the server sent. The record itself is internal.

  @type t :: %__MODULE__{
          value: boolean() | String.t() | number() | map() | nil,
          failed: boolean(),
          unreadable_field: String.t() | nil,
          reason_code: String.t() | nil,
          condition_index: integer() | nil,
          config_version: integer() | nil,
          rule_type: String.t() | nil,
          rule_id: String.t() | nil,
          variant_key: String.t() | nil,
          forced_variant: boolean()
        }

  defstruct [
    :value,
    # Wire path of the known field with the wrong JSON type, such as "metadata.id".
    :unreadable_field,
    :reason_code,
    :condition_index,
    :config_version,
    :rule_type,
    :rule_id,
    :variant_key,
    failed: false,
    forced_variant: false
  ]

  # Known fields of a typed record. An absent or null field is valid. A parent comes
  # before its members, so a member is only checked when its parent is an object.
  @known_fields [
    {["key"], :string},
    {["value"], :value},
    {["failed"], :boolean},
    {["reason"], :object},
    {["reason", "code"], :string},
    {["reason", "condition_index"], :integer},
    {["reason", "description"], :string},
    {["metadata"], :object},
    {["metadata", "id"], :integer},
    {["metadata", "version"], :integer},
    {["metadata", "description"], :string},
    {["metadata", "has_experiment"], :boolean},
    {["metadata", "config_version"], :integer},
    {["metadata", "rule_type"], :string},
    {["metadata", "rule_id"], :string},
    {["metadata", "variant_key"], :string},
    {["metadata", "forced_variant"], :boolean},
    # Checked like every known field, but not kept.
    {["metadata", "experiment_id"], :integer}
  ]

  @doc """
  Reads one record. Returns `nil` instead of a record when the data is not an object,
  and a failed flag as the legacy rendering of an unreadable typed record.
  """
  @spec read(term()) :: {t() | nil, term()}
  def read(%{"value" => _value} = data) do
    case Enum.find(@known_fields, fn {path, type} -> not valid?(get_in(data, path), type) end) do
      nil -> read_typed(data)
      {path, _type} -> {unreadable(path), %{"failed" => true}}
    end
  end

  def read(data) when is_map(data), do: {read_older(data), data}
  def read(data), do: {nil, data}

  @spec typed?(term()) :: boolean()
  def typed?(data), do: is_map(data) and Map.has_key?(data, "value")

  @spec unreadable?(t() | nil) :: boolean()
  def unreadable?(%__MODULE__{unreadable_field: field}), do: field != nil
  def unreadable?(nil), do: false

  defp unreadable(path),
    do: %__MODULE__{failed: true, unreadable_field: Enum.join(path, ".")}

  defp read_typed(data) do
    failed = data["failed"] == true
    reason = data["reason"] || %{}
    metadata = data["metadata"] || %{}
    # A failed record has no value, whatever it carries.
    value = if failed, do: nil, else: data["value"]

    record = %__MODULE__{
      value: value,
      failed: failed,
      reason_code: reason["code"],
      condition_index: to_int(reason["condition_index"]),
      config_version: to_int(metadata["config_version"]),
      rule_type: metadata["rule_type"],
      rule_id: metadata["rule_id"],
      variant_key: metadata["variant_key"],
      forced_variant: metadata["forced_variant"] == true
    }

    legacy = %{
      "enabled" => value not in [nil, false],
      "variant" => if(is_binary(value), do: value),
      "failed" => failed,
      "reason" => data["reason"],
      "metadata" => %{
        "id" => to_int(metadata["id"]),
        "version" => to_int(metadata["version"]),
        "has_experiment" => metadata["has_experiment"],
        "payload" => legacy_payload(value, failed, metadata["payload"])
      }
    }

    {record, legacy}
  end

  # An older record is read as leniently as before, so its results do not change. Any
  # rule metadata in it is ignored.
  defp read_older(data) do
    failed = data["failed"] == true
    variant = data["variant"]

    %__MODULE__{
      value:
        cond do
          failed -> nil
          is_nil(variant) -> data["enabled"] == true
          true -> variant
        end,
      failed: failed,
      reason_code: older_reason(data["reason"], "code"),
      condition_index: older_reason(data["reason"], "condition_index"),
      config_version: 1
    }
  end

  defp older_reason(%{} = reason, field), do: reason[field]
  defp older_reason(_reason, _field), do: nil

  # A number or object value is its own payload, and a payload sent with it is ignored.
  defp legacy_payload(_value, true, _payload), do: nil
  defp legacy_payload(value, _failed, _payload) when is_number(value) or is_map(value), do: value
  defp legacy_payload(_value, _failed, payload), do: payload

  defp valid?(nil, _type), do: true
  defp valid?(value, :string), do: is_binary(value)
  defp valid?(value, :boolean), do: is_boolean(value)
  defp valid?(value, :object), do: is_map(value)
  # JSON has one number type, so 2.0 is an integer.
  defp valid?(value, :integer),
    do: is_integer(value) or (is_float(value) and trunc(value) == value)

  defp valid?(value, :value),
    do: is_boolean(value) or is_binary(value) or is_number(value) or is_map(value)

  defp to_int(value) when is_float(value), do: trunc(value)
  defp to_int(value), do: value
end
