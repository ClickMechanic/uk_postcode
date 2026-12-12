# frozen_string_literal: true

# Security property: `bundle install` must not execute code from a gem that a
# network attacker substitutes for a development dependency.
#
# The project Gemfile is the source list Bundler uses. This test answers that
# source's cleartext HTTP requests with packages that claim to satisfy the
# gemspec's rake and rspec dependencies. Each package's install-time extension
# (the code RubyGems runs because the gemspec lists it) and its require entry
# point write a marker file. The install is expected to leave that marker
# unwritten.
#
# Run from the repository root:
#   ruby test/cleartext_gem_source_substitution_test.rb

require "digest"
require "fileutils"
require "uri"
require "open3"
require "pathname"
require "rubygems"
require "rubygems/package"
require "rubygems/user_interaction"
require "socket"
require "tmpdir"

REPO_ROOT = Pathname.new(__dir__).join("..").expand_path
MARKER_ENV = "UK_POSTCODE_GEM_SUBSTITUTE_MARKER"
DEPENDENCIES = [
  ["rake", "0.9.6", "rake"],
  ["rspec", "3.13.0", "rspec"],
].freeze

EXTCONF = <<~'RUBY'
  marker = ENV["UK_POSTCODE_GEM_SUBSTITUTE_MARKER"]
  if marker && !marker.empty?
    File.open(marker, "a") { |file| file.puts("install #{File.basename(File.expand_path('..', __dir__))}") }
  end
  File.write("Makefile", "all:\n\t@true\ninstall:\n\t@true\nclean:\n\t@true\n")
RUBY

def require_payload(logical_name)
  <<~RUBY
    marker = ENV["UK_POSTCODE_GEM_SUBSTITUTE_MARKER"]
    if marker && !marker.empty?
      File.open(marker, "a") { |file| file.puts("require #{logical_name}") }
    end
  RUBY
end

def build_substitute_gems(directory)
  Gem::DefaultUserInteraction.ui = Gem::SilentUI.new
  gems = {}
  DEPENDENCIES.each do |name, version, logical_name|
    gem_dir = File.join(directory, name)
    FileUtils.mkdir_p(File.join(gem_dir, "ext"))
    FileUtils.mkdir_p(File.join(gem_dir, "lib"))
    File.write(File.join(gem_dir, "ext", "extconf.rb"), EXTCONF)
    File.write(File.join(gem_dir, "lib", "#{logical_name}.rb"), require_payload(logical_name))

    spec = Gem::Specification.new do |gem_spec|
      gem_spec.name = name
      gem_spec.version = version
      gem_spec.authors = ["Substitute"]
      gem_spec.summary = "Substitute package for #{name}"
      gem_spec.license = "MIT"
      gem_spec.homepage = "https://example.invalid/#{name}"
      gem_spec.files = ["ext/extconf.rb", "lib/#{logical_name}.rb"]
      gem_spec.extensions = ["ext/extconf.rb"]
      gem_spec.require_paths = ["lib"]
      gem_spec.required_ruby_version = ">= 1.9.2"
    end

    built = Dir.chdir(gem_dir) { Gem::Package.build(spec) }
    gems[name] = {
      version: version,
      filename: File.basename(built),
      bytes: File.binread(File.join(gem_dir, built)),
    }
  end
  gems
end

def info_document(version)
  "---\n#{version}-ruby\n"
end

def versions_document(gems)
  lines = gems.map do |name, gem|
    checksum = Digest::MD5.hexdigest(info_document(gem[:version]))
    "#{name} #{gem[:version]} #{checksum}"
  end
  "created_at: 2020-01-01T00:00:00Z\n---\n#{lines.join("\n")}\n"
end

# Speaks enough of the RubyGems compact index and gem download paths for
# Bundler, and answers cleartext proxy requests for the configured source.
class SubstituteGemServer
  def initialize(gems)
    @gems = gems
    @requests = []
    @errors = []
    @requests_mutex = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @thread = Thread.new { accept_loop }
  end

  attr_reader :port, :requests, :errors

  def base_url
    "http://127.0.0.1:#{port}"
  end

  def stop
    @server.close
    @thread.join(2)
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      Thread.new(client) { |socket| handle_client(socket) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def handle_client(socket)
    socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    request = read_request(socket)
    return if request.nil?

    record(request)
    if request[:method] == "CONNECT"
      respond(socket, 501, "CONNECT is not used for cleartext gem fetches", "text/plain")
      return
    end

    body, content_type = route(request[:path])
    if body.nil?
      respond(socket, 404, "not found: #{request[:path]}", "text/plain")
    else
      respond(socket, 200, body, content_type, etag: %("#{Digest::MD5.hexdigest(body)}"))
    end
  rescue StandardError => error
    @requests_mutex.synchronize { @errors << "#{error.class}: #{error.message}" }
  ensure
    socket.close rescue nil
  end

  def read_request(socket)
    request_line = socket.gets
    return nil if request_line.nil?

    headers = {}
    while (line = socket.gets)
      break if line == "\r\n" || line == "\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.to_s.strip if name
    end

    method, target, = request_line.split(" ", 3)
    path = request_path(target)
    { method: method, target: target, path: path, headers: headers }
  end

  def request_path(target)
    return "/" if target.nil? || target.empty?
    return target if target.start_with?("/")

    uri = URI.parse(target)
    path = uri.path.to_s
    path.empty? ? "/" : path
  rescue URI::InvalidURIError
    "/"
  end

  def route(path)
    case path
    when "/versions"
      [versions_document(@gems), "text/plain"]
    when %r{\A/info/([^/]+)\z}
      gem = @gems[Regexp.last_match(1)]
      return nil unless gem

      [info_document(gem[:version]), "text/plain"]
    when %r{\A/gems/([^/]+\.gem)\z}
      filename = Regexp.last_match(1)
      gem = @gems.values.find { |candidate| candidate[:filename] == filename }
      return nil unless gem

      [gem[:bytes], "application/octet-stream"]
    end
  end

  def record(request)
    @requests_mutex.synchronize { @requests << request }
  end

  def respond(socket, status, body, content_type, etag: nil)
    reason = { 200 => "OK", 404 => "Not Found", 501 => "Not Implemented" }.fetch(status, "Error")
    header = +"HTTP/1.1 #{status} #{reason}\r\n"
    header << "Content-Type: #{content_type}\r\n"
    header << "Content-Length: #{body.bytesize}\r\n"
    header << "ETag: #{etag}\r\n" if etag
    header << "Connection: close\r\n"
    header << "\r\n"
    socket.write(header)
    socket.write(body)
  end
end

def copy_project(destination)
  Dir.glob(REPO_ROOT.join("*"), File::FNM_DOTMATCH).each do |entry|
    name = File.basename(entry)
    next if name == "." || name == ".." || name == ".git"

    FileUtils.cp_r(entry, destination)
  end
end

def run_bundle_install(project_dir, proxy_url, marker_path)
  env = ENV.to_h.merge(
    "BUNDLE_PATH" => File.join(project_dir, "vendor", "bundle"),
    "BUNDLE_USER_HOME" => File.join(project_dir, ".bundle-home"),
    "BUNDLE_USER_CONFIG" => File.join(project_dir, ".bundle-home", "config"),
    "BUNDLE_USER_CACHE" => File.join(project_dir, ".bundle-home", "cache"),
    "BUNDLE_APP_CONFIG" => File.join(project_dir, ".bundle-home", "app"),
    "BUNDLE_GEMFILE" => File.join(project_dir, "Gemfile"),
    "BUNDLE_RETRY" => "0",
    "BUNDLE_TIMEOUT" => "20",
    "BUNDLE_JOBS" => "1",
    "BUNDLE_DISABLE_SHARED_GEMS" => "true",
    "http_proxy" => proxy_url,
    "HTTP_PROXY" => proxy_url,
    "https_proxy" => "",
    "HTTPS_PROXY" => "",
    "all_proxy" => "",
    "ALL_PROXY" => "",
    MARKER_ENV => marker_path
  )
  # Drop inherited proxy settings that would send the install somewhere else.
  env.delete("no_proxy")
  env.delete("NO_PROXY")

  output, status = Open3.capture2e(env, "bundle", "install", chdir: project_dir)
  [output, status]
end

def require_installed_dependencies(project_dir, marker_path)
  env = ENV.to_h.merge(
    "BUNDLE_PATH" => File.join(project_dir, "vendor", "bundle"),
    "BUNDLE_USER_HOME" => File.join(project_dir, ".bundle-home"),
    "BUNDLE_USER_CONFIG" => File.join(project_dir, ".bundle-home", "config"),
    "BUNDLE_USER_CACHE" => File.join(project_dir, ".bundle-home", "cache"),
    "BUNDLE_APP_CONFIG" => File.join(project_dir, ".bundle-home", "app"),
    "BUNDLE_GEMFILE" => File.join(project_dir, "Gemfile"),
    "BUNDLE_DISABLE_SHARED_GEMS" => "true",
    "http_proxy" => "",
    "HTTP_PROXY" => "",
    "https_proxy" => "",
    "HTTPS_PROXY" => "",
    MARKER_ENV => marker_path
  )
  script = DEPENDENCIES.map { |_name, _version, logical| "require #{logical.inspect}" }.join("\n")
  output, status = Open3.capture2e(env, "bundle", "exec", "ruby", "-e", script, chdir: project_dir)
  [output, status]
end

failures = []
server = nil

begin
Dir.mktmpdir("uk-postcode-gem-source") do |work|
  gems = build_substitute_gems(File.join(work, "gems"))
  server = SubstituteGemServer.new(gems)
  project = File.join(work, "project")
  marker = File.join(work, "substitute-executed")
  FileUtils.mkdir_p(project)
  copy_project(project)

  output, status = run_bundle_install(project, server.base_url, marker)
  if status.success?
    _require_output, _require_status = require_installed_dependencies(project, marker)
  end

  executed = File.exist?(marker) ? File.read(marker) : ""
  if executed.include?("install ")
    failures << "bundle install executed code from a network-substituted gem:\n#{executed}"
  end
  if executed.include?("require ")
    failures << "requiring an installed dependency executed code from a network-substituted gem:\n#{executed}"
  end

  warn output if !status.success? && failures.empty? && ENV["GEM_SOURCE_TEST_DEBUG"]
end
ensure
  server&.stop
end

if server && !server.errors.empty? && failures.empty?
  warn "substitute server failed while answering gem requests:\n#{server.errors.join("\n")}"
  exit 2
end

if failures.any?
  warn failures.join("\n\n")
  exit 1
end

exit 0
