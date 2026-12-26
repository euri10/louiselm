-- Offline, fixed advertised choices for the real configured-owner batch gate.
require("louiselm.dev.mock_agent").run({
  usage = { inputTokens = 6, cachedReadTokens = 8, outputTokens = 2, totalTokens = 16 },
  config_options = {
    {
      id = "model",
      name = "Model",
      type = "select",
      category = "model",
      currentValue = "small",
      options = { { value = "small", name = "Small" }, { value = "sol", name = "Sol" } },
    },
    {
      id = "effort",
      name = "Effort",
      category = "thought_level",
      type = "select",
      currentValue = "low",
      options = { { value = "low", name = "Low" }, { value = "max", name = "Max" } },
    },
    {
      id = "mode",
      name = "Access",
      category = "mode",
      type = "select",
      currentValue = "default",
      options = { { value = "default", name = "Default" }, { value = "full", name = "Full access" } },
    },
  },
})
