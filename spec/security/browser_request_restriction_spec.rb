# frozen_string_literal: true

require 'socket'
require 'tempfile'
require 'critical_path_css/configuration'
require 'critical_path_css/css_fetcher'

# Security property: critical CSS generation may load the configured page and
# its same-host resources, including same-host redirects, but the browser it
# launches must not send a request to any other host. Markup on the scanned
# page (images, frames, stylesheets, fonts, redirects, meta refresh) is
# attacker-controlled when that page contains content an outsider can change.
#
# CriticalPathCss.generate, CriticalPathCss.generate_all, the
# critical_path_css:generate rake task, and the assets:precompile hook all call
# CssFetcher#fetch_route / #fetch and are covered by the tests of those methods.
# rubocop:disable Metrics/BlockLength
RSpec.describe 'critical CSS browser requests' do
  class RecordingHttpServer
    attr_reader :bind, :port
    attr_writer :dispatch

    def initialize(bind)
      @bind = bind
      @requests = []
      @mutex = Mutex.new
      @server = TCPServer.new(bind, 0)
      @port = @server.addr[1]
      @thread = Thread.new { accept_loop }
    end

    def base
      "http://#{bind}:#{port}"
    end

    def snapshot
      @mutex.synchronize { @requests.dup }
    end

    def clear
      @mutex.synchronize { @requests.clear }
    end

    def stop
      @server.close
    rescue IOError
      nil
    ensure
      @thread.kill
    end

    private

    def accept_loop
      loop { serve(@server.accept) }
    rescue IOError, Errno::EBADF
      nil
    end

    def serve(client)
      raw = read_http(client)
      method, target, = raw.lines.first.to_s.split(' ')
      path = request_path(target)
      @mutex.synchronize { @requests << { method: method, path: path } }
      status, headers, body = response_for(path)
      write_response(client, status, headers, body)
    rescue StandardError
      nil
    ensure
      begin
        client.close
      rescue IOError
        nil
      end
    end

    def read_http(client)
      buf = +''
      while !buf.include?("\r\n\r\n") && buf.bytesize < 65_536
        break unless client.wait_readable(2)

        buf << client.read_nonblock(4096)
      end
      buf
    rescue EOFError, IO::WaitReadable
      buf
    end

    def request_path(target)
      path = target.to_s.sub(%r{\Ahttps?://[^/]+}, '')
      path = path.split('?', 2).first
      path = '/' if path.nil? || path.empty?
      path
    end

    def response_for(path)
      if defined?(@dispatch) && @dispatch[path]
        @dispatch[path].call
      else
        ['200 OK', { 'Content-Type' => 'text/plain' }, 'ok']
      end
    end

    def write_response(client, status, headers, body)
      body = body.to_s
      header_lines = ["HTTP/1.1 #{status}"]
      headers.each { |key, value| header_lines << "#{key}: #{value}" }
      header_lines << "Content-Length: #{body.bytesize}"
      header_lines << 'Connection: close'
      client.write(header_lines.join("\r\n") + "\r\n\r\n")
      client.write(body)
    end
  end

  def self.ensure_local_address(ip)
    TCPServer.new(ip, 0).close
  rescue Errno::EADDRNOTAVAIL
    added = system('ip', 'addr', 'add', "#{ip}/32", 'dev', 'lo') ||
            system('sudo', '-n', 'ip', 'addr', 'add', "#{ip}/32", 'dev', 'lo')
    raise "cannot bind #{ip}; add it to the loopback interface" unless added

    TCPServer.new(ip, 0).close
  end

  def self.ensure_runtime!
    root = CriticalPathCss::CssFetcher::GEM_ROOT
    Dir.chdir(root) do
      unless File.exist?('node_modules/penthouse/package.json')
        install = ['npm', 'install', '--omit=dev', '--ignore-scripts',
                   '--no-audit', '--no-fund']
        ok = system(*install)
        raise 'npm install failed' unless ok
      end

      chrome = Dir['node_modules/puppeteer/.local-chromium/*/chrome-linux/chrome'].first
      return if chrome && File.executable?(chrome)

      ok = system('node', '-e', <<~JS)
        const puppeteer = require('puppeteer');
        const rev = require('puppeteer/package.json').puppeteer.chromium_revision;
        const fetcher = puppeteer.createBrowserFetcher();
        const info = fetcher.revisionInfo(rev);
        (info.local ? Promise.resolve(info) : fetcher.download(rev))
          .then((downloaded) => process.stdout.write(downloaded.executablePath + '\\n'));
      JS
      raise 'failed to download the Chromium revision puppeteer 1.15.0 launches' unless ok
    end
  end

  before(:all) do # rubocop:disable Metrics/BlockLength
    self.class.ensure_local_address('10.255.255.1')
    self.class.ensure_local_address('169.254.1.1')
    self.class.ensure_runtime!

    @site = RecordingHttpServer.new('127.0.0.1')
    @loopback = RecordingHttpServer.new('127.0.0.2')
    @private = RecordingHttpServer.new('10.255.255.1')
    @link_local = RecordingHttpServer.new('169.254.1.1')
    @forbidden = [@loopback, @private, @link_local]

    css = Tempfile.new(['critical', '.css'])
    css.write("p { color: red; }\n")
    css.close
    @css_path = css.path

    markup = <<~HTML
      <!DOCTYPE html>
      <html>
      <head>
        <link rel="stylesheet" href="#{@private.base}/evil.css">
        <style>
          @font-face { font-family: OffHost; src: url("#{@link_local.base}/font.woff"); }
          p { font-family: OffHost; }
          body { background-image: url("#{@loopback.base}/bg.png"); }
        </style>
      </head>
      <body>
        <p>visible</p>
        <img src="/same.png" alt="">
        <img src="/redir-img" alt="">
        <img src="#{@private.base}/pixel.png" alt="">
        <iframe src="#{@link_local.base}/frame"></iframe>
      </body>
      </html>
    HTML

    @site.dispatch = {
      '/markup' => -> { ['200 OK', { 'Content-Type' => 'text/html' }, markup] },
      '/same.png' => -> { ['200 OK', { 'Content-Type' => 'image/png' }, 'png'] },
      '/redir-img' => lambda {
        location = "#{@loopback.base}/from-subresource-redirect"
        ['302 Found', { 'Location' => location }, '']
      },
      '/offsite' => lambda {
        location = "#{@private.base}/from-document-redirect"
        ['302 Found', { 'Location' => location }, '']
      },
      '/meta' => lambda {
        html = <<~HTML
          <!DOCTYPE html>
          <html>
          <head>
            <meta http-equiv="refresh" content="0;url=#{@link_local.base}/from-meta">
          </head>
          <body><p>visible</p><img src="/same.png" alt=""></body>
          </html>
        HTML
        ['200 OK', { 'Content-Type' => 'text/html' }, html]
      },
      '/hop' => -> { ['302 Found', { 'Location' => '/clean' }, ''] },
      '/clean' => lambda {
        html = '<!DOCTYPE html><html><body><p>visible</p>' \
               '<img src="/same.png" alt=""></body></html>'
        ['200 OK', { 'Content-Type' => 'text/html' }, html]
      }
    }

    @config = CriticalPathCss::Configuration.new(
      'base_url' => @site.base,
      'css_paths' => [@css_path],
      'routes' => ['/markup', '/offsite', '/meta', '/hop', '/clean'],
      'penthouse_options' => {
        'timeout' => 20_000,
        'renderWaitTime' => 50
      }
    )
    @fetcher = CriticalPathCss::CssFetcher.new(@config)
  end

  after(:all) do
    [@site, @loopback, @private, @link_local].compact.each(&:stop)
    File.delete(@css_path) if @css_path && File.exist?(@css_path)
  end

  before do
    ([@site] + @forbidden).each(&:clear)
  end

  def forbidden_requests
    @forbidden.flat_map(&:snapshot)
  end

  def site_paths
    @site.snapshot.map { |request| request[:path] }
  end

  def expect_no_foreign_requests
    hits = forbidden_requests
    message = "generation contacted a host other than #{@site.base}: #{hits.inspect}"
    expect(hits).to be_empty, message
  end

  def expect_page_was_rendered(css)
    expect(site_paths).to include('/same.png')
    message = "critical css was not produced from the configured page: #{css.inspect}"
    expect(css).to match(/color:\s*red/i), message
  end

  describe 'CssFetcher#fetch_route' do
    it 'does not request other hosts referenced by markup on the configured page' do
      css = @fetcher.fetch_route('/markup')

      expect_no_foreign_requests
      expect_page_was_rendered(css)
    end

    it 'does not follow a document redirect onto another host' do
      @fetcher.fetch_route('/offsite')

      expect_no_foreign_requests
    end

    it 'does not follow a meta refresh onto another host' do
      css = @fetcher.fetch_route('/meta')

      expect_no_foreign_requests
      expect_page_was_rendered(css)
    end

    it 'still renders a page reached by a redirect that stays on the configured host' do
      css = @fetcher.fetch_route('/hop')

      expect_no_foreign_requests
      expect_page_was_rendered(css)
      expect(site_paths).to include('/clean')
    end
  end

  describe 'CssFetcher#fetch' do
    it 'does not request other hosts for any configured route' do
      result = @fetcher.fetch

      expect_no_foreign_requests
      expect(result['/markup']).to match(/color:\s*red/i)
      expect(result['/hop']).to match(/color:\s*red/i)
      expect(result['/clean']).to match(/color:\s*red/i)
      expect(site_paths).to include('/same.png')
    end
  end
end
# rubocop:enable Metrics/BlockLength
