-- /notifications: desktop notifications on or off, in every window at once. maki asks the same file before its own
-- ("done", "needs you": patches/maki-zz-quiet.patch), the model's come from notify_user (nominal.live).
local util = require("nominal.util")
local M = {}

local FILE = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "notifications")

function M.on()
  return util.trim(maki.fs.read(FILE)) ~= "off"
end

maki.api.register_command({
  name = "/notifications",
  description = "Desktop notifications: /notifications off, /notifications on",
  nargs = "?",
  handler = function(opts)
    local arg = util.trim(opts.args):lower()
    local on = arg == "on" or (arg ~= "off" and not M.on())
    maki.fs.mkdir(maki.fs.dirname(FILE), { parents = true })
    local ok, err = maki.fs.atomic_write(FILE, on and "on" or "off")
    if not ok then
      return maki.ui.flash("Not saved: " .. tostring(err))
    end
    maki.ui.flash(on and "Desktop notifications are on" or "Desktop notifications are off, in all windows")
  end,
})

return M
