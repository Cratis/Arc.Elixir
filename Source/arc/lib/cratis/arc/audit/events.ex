# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

# The events `Cratis.Arc.Audit.Chronicle` appends, one per audited action. Their ids and fields are those of
# Arc for .NET (`Cratis.Arc.Chronicle.Auditing`), so every Arc implementation writes the same audit trail.

defmodule Cratis.Arc.Audit.Events.RehearsalSelectionConfirmed do
  @moduledoc "AuthProxy confirmed that a caller may select a rehearsal."
  use Cratis.Chronicle.Events.EventType, id: "RehearsalSelectionConfirmed"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end

defmodule Cratis.Arc.Audit.Events.RehearsalSelectionRefused do
  @moduledoc "A caller was refused a rehearsal, by the confirmation AuthProxy asked for or on a request."
  use Cratis.Chronicle.Events.EventType, id: "RehearsalSelectionRefused"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
    field :refusal, :string
  end
end

defmodule Cratis.Arc.Audit.Events.RehearsalRevalidationRefused do
  @moduledoc "An earlier rehearsal selection no longer holds."
  use Cratis.Chronicle.Events.EventType, id: "RehearsalRevalidationRefused"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
    field :refusal, :string
  end
end

defmodule Cratis.Arc.Audit.Events.TenantSelectionConfirmed do
  @moduledoc "A host confirmed that a caller may select a tenant."
  use Cratis.Chronicle.Events.EventType, id: "TenantSelectionConfirmed"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end

defmodule Cratis.Arc.Audit.Events.TenantSelectionRefused do
  @moduledoc "A host refused a caller a tenant."
  use Cratis.Chronicle.Events.EventType, id: "TenantSelectionRefused"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end

defmodule Cratis.Arc.Audit.Events.TenantRevalidationRefused do
  @moduledoc "An earlier tenant selection no longer holds."
  use Cratis.Chronicle.Events.EventType, id: "TenantRevalidationRefused"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end

defmodule Cratis.Arc.Audit.Events.NonDefaultContextAccepted do
  @moduledoc "A host reached directly ran a request in a rehearsal."
  use Cratis.Chronicle.Events.EventType, id: "NonDefaultContextAccepted"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end

defmodule Cratis.Arc.Audit.Events.AvailabilityOverridesUsed do
  @moduledoc "A request carried availability overrides the caller may apply."
  use Cratis.Chronicle.Events.EventType, id: "AvailabilityOverridesUsed"

  schema do
    field :tenant, :string
    field :rehearsal, :string
    field :detail, :string
  end
end
