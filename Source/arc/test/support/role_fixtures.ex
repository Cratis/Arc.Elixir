# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ArcRoles.Reader do
  @moduledoc "Reads the workspace."
  use Cratis.Arc.Role
end

defmodule ArcRoles.Maintainer do
  @moduledoc "Runs the workspace.\n\nHeld by the owners."
  use Cratis.Arc.Role,
    name: "workspace-maintainer",
    carries: [ArcRoles.Reader, "cratis-identity:access-administrator"],
    operator_only: true
end

defmodule ArcRoles.Staff do
  @moduledoc "Runs the service."
  use Cratis.Arc.SystemOwnerRole
end

defmodule ArcRoles.Workspace.Rename do
  @moduledoc false
  use Cratis.Arc.Command
  authorize roles: [ArcRoles.Maintainer, ArcRoles.Reader]

  schema do
    field :id, :uuid, key: true
  end

  def handle(_command, _ctx), do: {:ok, :renamed}
end

defmodule ArcRoles.Workspace.Audit do
  @moduledoc false
  use Cratis.Arc.Command
  authorize roles: ["Auditor"]

  schema do
    field :id, :uuid, key: true
  end

  def handle(_command, _ctx), do: {:ok, :audited}
end

defmodule ArcRoles.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [
      ArcRoles.Reader,
      ArcRoles.Maintainer,
      ArcRoles.Staff,
      ArcRoles.Workspace.Rename,
      ArcRoles.Workspace.Audit
    ],
    roles: [
      [
        name: "Support",
        description: "Helps customers",
        carries: [ArcRoles.Reader],
        operator_only: true
      ]
    ]
end
