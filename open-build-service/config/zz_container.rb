# Container-deployment settings for the baked OBS frontend. CI adds this as
# src/api/config/initializers/zz_container.rb -- a NEW file, so no upstream
# file is replaced; "zz_" makes it run after all upstream initializers.

# Puma is the web server in this stack (traefik only proxies and can't see the
# container's public/), so Rails must serve public/assets itself. Upstream's
# production.rb turns this off, expecting Apache/nginx in front. Set here, it
# still takes effect: the middleware stack is built after the initializers.
Rails.application.config.public_file_server.enabled = true

# options.yml is plain YAML (no ERB), but CONFIG is an ordinary Hash that OBS
# only reads at request time for these keys, so .env can override them here.
{
  'OBS_PROXY_AUTH_LOGIN_PAGE'    => 'proxy_auth_login_page',
  'OBS_PROXY_AUTH_LOGOUT_PAGE'   => 'proxy_auth_logout_page',
  'OBS_PROXY_AUTH_ACCOUNT_PAGE'  => 'proxy_auth_account_page',
  'OBS_PROXY_AUTH_REGISTER_PAGE' => 'proxy_auth_register_page'
}.each do |env, key|
  CONFIG[key] = ENV[env] if ENV[env].present?
end

# Session secret: Rails 5.2 already prefers ENV['SECRET_KEY_BASE'] in
# production. The image only ships a placeholder config/secret.key so that
# upstream's secret_token.rb (which raises without that file) is happy; make
# sure the placeholder can never end up being the real secret.
if Rails.env.production?
  raise 'SECRET_KEY_BASE env not set (required in production)' if ENV['SECRET_KEY_BASE'].blank?
  Rails.application.config.secret_key_base = ENV['SECRET_KEY_BASE']
end

# Architecture Availability is set by admins in the web UI (database ->
# configuration.xml -> backend schedulers). But upstream's clock job
# (WorkerStatus#update_workerstatus_cache, every 30 s) sets
# Architecture.available = true for every scheduler the backend reports --
# upstream's own "FIXME2.5 ... gross hack, not connected at all to the backend
# config" -- and the backend reports every bs_sched.<arch>.lock, including
# stopped schedulers. Disabled architectures therefore came back on their own.
# Keep upstream's queue statistics, drop the availability write-back. (The
# frontend CI drift guard checks upstream's method, see the workflow.)
module ObsKeepArchitectureAvailability
  private

  def parse_daemon_infos(daemon)
    return unless daemon['type'] == 'scheduler'
    arch = daemon['arch']
    queue = daemon.get('queue')
    return unless queue
    ['high', 'next', 'med', 'low'].each { |key| add_squeue("squeue_#{key}_#{arch}", queue[key]) }
  end
end
Rails.application.config.to_prepare { WorkerStatus.prepend(ObsKeepArchitectureAvailability) }

# Architecture Availability checkboxes (Admin > Architectures, webui2): each
# click PATCHes /architectures/:id, and the controller saves
# `available: params[:available] == 'true'`. But upstream's page disables the
# checkbox in its `ajax:before` handler, and jquery_ujs serializes the
# (now disabled, hence skipped) input only afterwards -- so the request never
# carries `available`, and every click, check or uncheck, saved `false`.
# One click is one request, so a missing value can only mean "flip it": use
# the parameter when present (e.g. once upstream fixes its page), otherwise
# toggle the stored value. (Frontend CI drift guard checks upstream's action.)
module ObsArchitectureToggleFix
  def update
    unless params.key?(:available)
      params[:available] = (!Architecture.find(params[:id]).available).to_s
    end
    super
  end
end
Rails.application.config.to_prepare { Webui::ArchitecturesController.prepend(ObsArchitectureToggleFix) }

# ActionCable: `rails/all` loads it, and Rails 5.2 mounts its WebSocket server
# at /cable unless mount_path is nil -- but OBS 2.10 has no channels
# (app/channels doesn't exist) and nothing subscribes. The endpoint only
# exposes websocket-driver/-extensions (pinned at 0.8.2/0.1.5 by upstream's
# Gemfile.lock) to unauthenticated clients, see .trivyignore. Unmount it; the
# mount happens in an after_initialize hook, so setting it here still counts.
# (Frontend CI drift guard fails if upstream adds app/channels.)
Rails.application.config.action_cable.mount_path = nil

# Nokogiri's HTML5 parser clones unclosed formatting elements (<b>, <font>, ...)
# into later blocks, so memory grows with the square of the input size
# (GHSA-gqcm-cgjr-rj43, 8 KB -> 400 MB). Fixed in nokogiri 1.19.8, but upstream's
# Gemfile.lock pins 1.15.7. OBS feeds comments (up to 65535 characters),
# announcements and status messages to it through Sanitize.fragment in
# lib/obsapi/markdown_renderer.rb. Above 2000 bytes (~28 MB per the advisory),
# escape every "<" first: no tag reaches the parser, so nothing can be cloned.
# Markdown still works there; raw HTML tags just show up as text.
# (Frontend CI drift guard checks the renderer and the gem version.)
module ObsSanitizeHtmlLimit
  MAX_HTML_BYTES = 2000

  def fragment(html)
    html = html.gsub('<', '&lt;') if html && html.bytesize > MAX_HTML_BYTES
    super(html)
  end
end
Sanitize.prepend(ObsSanitizeHtmlLimit)
