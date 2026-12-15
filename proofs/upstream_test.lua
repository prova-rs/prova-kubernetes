-- Pins this package holds on unmerged or unreleased upstream work. Each reminder is due once its
-- upstream moves; `heed = ["upstream"]` in prova.toml makes a due one fail the run.

local ok, github = pcall(require, "prova.github")
if ok then
  prova.remind("prova-jwt#1 merged", { when = github.merged("prova-rs/prova-jwt#1"), tags = { "upstream" }, requires = { "internet" } },
    "pin jwt to the released tag (tag = \"v1\") in prova.toml's [dependencies], replacing rev = \"fc0a4e3\"")
end
