-- witan language server for Neovim 0.12+ (built-in vim.lsp).
local LAUNCH_SPEC_VERSION = 1
local LISTS = {
  'witan.listReadyTasks', 'witan.listProjects', 'witan.listMyWork',
  'witan.listStaleRefs', 'witan.listCallers', 'witan.listCrossRepoImpact',
}

-- The folder a command applies to: the current file's, else the cwd's.
local function here()
  local name = vim.api.nvim_buf_get_name(0)
  return vim.uri_from_fname(vim.bo.buftype == '' and name ~= '' and name or vim.fn.getcwd())
end

-- The witan client with the innermost workspace folder holding uri. Neovim
-- starts one client per git root, and a client refuses a folder it does not
-- serve. A nested checkout (a submodule) is inside its parent's folder too,
-- so the longest root wins, as it does in the server's own routing.
local function client(uri)
  local path = vim.uri_to_fname(uri)
  local best, best_len = nil, -1
  for _, c in ipairs(vim.lsp.get_clients({ name = 'witan' })) do
    for _, folder in ipairs(c.workspace_folders or {}) do
      local root = vim.uri_to_fname(folder.uri)
      if #root > best_len and vim.fs.relpath(root, path) then
        best, best_len = c, #root
      end
    end
  end
  if best then return best end
  error('witan: no witan server has a workspace folder holding ' .. path)
end

-- One quickfix item per row: a file location when the row has one.
local function qf_item(row)
  local function get(key) return row[key] ~= vim.NIL and row[key] or nil end
  local text = get('slug') and ('%s (%s) %s'):format(row.slug, get('status') or get('phase') or '', row.title)
    or get('memory') and ('%s %s: %s [%s]'):format(row.memory, row.title, row.symbol_ref, row.status)
    or ('%s  %s %s:%s'):format(row.title, row.repo, row.path, get('line') or '')
  if get('wave') then
    -- A project's task by dependency wave (witan.listProjectTasks).
    local waits = #row.open_blockers > 0 and (' (waits on %s)'):format(table.concat(row.open_blockers, ', ')) or ''
    text = ('wave %d | %s%s%s'):format(row.wave, text, row.outside and ' [another project]' or '', waits)
  end
  local item = { text = text }
  if get('uri') then
    item.filename = vim.uri_to_fname(row.uri)
    item.lnum = get('line') or 1
  end
  return item
end

local function show_list(command, result)
  local rows = result
  if not vim.islist(result) then
    rows = {}
    for _, key in ipairs({ 'for_branch', 'ready', 'projects', 'tasks', 'refs' }) do
      vim.list_extend(rows, result[key] or {})
    end
  end
  vim.fn.setqflist({}, ' ', { title = command, items = vim.tbl_map(qf_item, rows) })
  vim.cmd.copen()
end

local function exec(c, command, arguments, on_result)
  c:request('workspace/executeCommand', { command = command, arguments = arguments },
    function(err, result)
      if err then
        return vim.notify(command .. ': ' .. err.message, vim.log.levels.ERROR)
      end
      on_result(result)
    end)
end

-- Run a launch spec in a terminal, per ADR 0012's launch contract.
local function run_spec(c, spec, uri)
  if spec.version ~= LAUNCH_SPEC_VERSION then
    return vim.notify(('witan: launch spec version %s is not one this config knows (%d)')
      :format(spec.version, LAUNCH_SPEC_VERSION), vim.log.levels.ERROR)
  end
  if not spec.launchable then
    return vim.notify(('witan: %s not launched: %s'):format(spec.slug, spec.message or spec.reason),
      vim.log.levels.WARN)
  end
  local env = vim.fn.environ()
  for _, name in ipairs(spec.unset_env) do env[name] = nil end
  for name, value in pairs(spec.env) do env[name] = value end
  vim.cmd.tabnew()
  local ok, job = pcall(vim.fn.jobstart, spec.argv, { term = true, cwd = spec.cwd, env = env, clear_env = true })
  if ok and job > 0 then return end
  vim.cmd.tabclose()
  vim.notify(('witan: %s did not start: %s'):format(spec.argv[1], job), vim.log.levels.ERROR)
  if spec.claim ~= vim.NIL then
    -- Don't leave the task held for the lease when no agent is behind it.
    exec(c, 'witan.releaseTask', { { slug = spec.slug, claimed_at = spec.claim.claimed_at, uri = uri } },
      function(r) vim.notify(('witan: released %s: %s'):format(spec.slug, vim.inspect(r))) end)
  end
end

local function launch(command)
  return function(opts)
    local uri = here()
    local c = client(uri)
    exec(c, command, { { slug = opts.args, uri = uri } }, function(spec) run_spec(c, spec, uri) end)
  end
end

local commands = {}
for _, name in ipairs(LISTS) do
  -- Lenses and code actions run their command through these, so the rows
  -- land in quickfix instead of being dropped by the default handler.
  commands[name] = function(cmd, ctx)
    exec(vim.lsp.get_client_by_id(ctx.client_id), cmd.command, cmd.arguments,
      function(result) show_list(cmd.command, result) end)
  end
end

vim.lsp.config('witan', {
  cmd = { 'witan', 'lsp' },
  root_markers = { '.git' },
  commands = commands,
})
vim.lsp.enable('witan')
vim.lsp.codelens.enable(true)

-- A work list's optional argument: a scope, or a wp- slug for one project.
local SCOPES = { 'repo', 'repo+unfiled', 'all' }
local function list(command)
  return function(opts)
    local uri = here()
    local args = { uri = uri }
    if vim.startswith(opts.args, 'wp-') then
      args.project = opts.args
    elseif opts.args ~= '' then
      args.scope = opts.args
    end
    exec(client(uri), command, { args }, function(result) show_list(command, result) end)
  end
end
local scoped = {
  nargs = '?',
  complete = function(lead)
    return vim.tbl_filter(function(s) return vim.startswith(s, lead) end, SCOPES)
  end,
}
vim.api.nvim_create_user_command('WitanReady', list('witan.listReadyTasks'), scoped)
vim.api.nvim_create_user_command('WitanProjects', list('witan.listProjects'), scoped)
vim.api.nvim_create_user_command('WitanMyWork', list('witan.listMyWork'), scoped)
vim.api.nvim_create_user_command('WitanStaleRefs', list('witan.listStaleRefs'), {})
vim.api.nvim_create_user_command('WitanWaves', function(opts)
  local uri = here()
  exec(client(uri), 'witan.listProjectTasks', { { uri = uri, project = opts.args } },
    function(result) show_list('witan.listProjectTasks', result) end)
end, { nargs = 1 })
vim.api.nvim_create_user_command('WitanRunTask', launch('witan.runTask'), { nargs = 1 })
vim.api.nvim_create_user_command('WitanRunProject', launch('witan.runProject'), { nargs = 1 })
