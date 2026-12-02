# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Samples.ObservableCollectionWithGuid.ObservableCollectionWithGuidItem do
  @moduledoc "An item identified by a GUID, so the change set keys on a value that is not a number."

  use Cratis.Chronicle.Schema

  schema do
    field :id, :uuid
    field :label, :string
  end
end
