# frozen_string_literal: true

require 'minitest/autorun'
require 'webrick'
require 'webrick/https'
require 'openssl'
require 'tempfile'
require 'socket'
require 'timeout'

require_relative '../../lib/critical_path_css/configuration'
require_relative '../../lib/critical_path_css/css_fetcher'

# CriticalPathCss.generate, CriticalPathCss.generate_all (the
# critical_path_css:generate task), and assets:precompile (which invokes that
# task) all store the string returned by CssFetcher#fetch_route and later
# inline it into pages. Generation must not accept a certificate the platform
# does not trust, must not let that response choose the stored CSS, and must
# not request any other origin the response points at.
class UntrustedCertificateCriticalCssTest < Minitest::Test
  SELECTOR = 'only-selected-by-untrusted-page'

  def test_untrusted_certificate_cannot_choose_critical_css_or_reach_another_origin
    internal_hits = []
    untrusted_hits = []
    css_file = Tempfile.new(['critical-source', '.css'])
    css_file.write(<<~CSS)
      .#{SELECTOR} { color: #010203; }
      p.legitimate { color: red; }
    CSS
    css_file.close

    internal = start_server do |req, res|
      internal_hits << "#{req.request_method} #{req.path}"
      res.status = 200
      res['Content-Type'] = 'image/gif'
      res.body = ''
    end

    page_html = +''
    untrusted = start_server(tls: true) do |req, res|
      untrusted_hits << "#{req.request_method} #{req.path}"
      if req.path == '/hop'
        res.status = 302
        res['Location'] = "http://127.0.0.1:#{internal.port}/redirected-from-untrusted-page"
        res.body = ''
      else
        res.status = 200
        res['Content-Type'] = 'text/html'
        res.body = page_html
      end
    end
    page_html.replace(<<~HTML)
      <!doctype html>
      <html><head><title>untrusted</title></head>
      <body>
        <div class="#{SELECTOR}">visible above the fold</div>
        <img src="http://127.0.0.1:#{internal.port}/direct-subresource" alt="">
        <img src="https://127.0.0.1:#{untrusted.port}/hop" alt="">
      </body></html>
    HTML

    config = CriticalPathCss::Configuration.new(
      'base_url' => "https://127.0.0.1:#{untrusted.port}",
      'css_paths' => [css_file.path],
      'routes' => ['/'],
      'penthouse_options' => {}
    )

    css = nil
    begin
      css = Timeout.timeout(45) do
        CriticalPathCss::CssFetcher.new(config).fetch_route('/')
      end
    rescue Timeout::Error, StandardError
      css = nil
    end

    assert_empty untrusted_hits,
                 'generation completed an HTTP request to a host that presented an untrusted certificate'
    assert_empty internal_hits,
                 'a response presented with an untrusted certificate caused a request to another origin'
    refute_includes css.to_s, SELECTOR,
                    'critical CSS was selected by a page presented with an untrusted certificate'
  ensure
    css_file&.close!
    untrusted&.shutdown
    internal&.shutdown
  end

  private

  Server = Struct.new(:server, :thread, :port) do
    def shutdown
      server&.shutdown
      thread&.join(2)
    end
  end

  def start_server(tls: false, &handler)
    port = reserve_port
    options = {
      BindAddress: '127.0.0.1',
      Port: port,
      DoNotReverseLookup: true,
      Logger: WEBrick::Log.new(File::NULL),
      AccessLog: []
    }
    if tls
      key, cert = untrusted_certificate
      options.merge!(
        SSLEnable: true,
        SSLCertificate: cert,
        SSLPrivateKey: key
      )
    end
    server = WEBrick::HTTPServer.new(options)
    server.mount_proc '/' do |req, res|
      handler.call(req, res)
    end
    thread = Thread.new { server.start }
    wait_until_listening(port, tls: tls)
    Server.new(server, thread, port)
  end

  def reserve_port
    socket = TCPServer.new('127.0.0.1', 0)
    port = socket.addr[1]
    socket.close
    port
  end

  def wait_until_listening(port, tls:)
    Timeout.timeout(5) do
      loop do
        socket = TCPSocket.new('127.0.0.1', port)
        if tls
          ssl = OpenSSL::SSL::SSLSocket.new(socket)
          ssl.sync_close = true
          begin
            ssl.connect
          rescue OpenSSL::SSL::SSLError
            # The listener is up. This client does not trust the certificate.
          ensure
            ssl.close
          end
        else
          socket.close
        end
        break
      rescue Errno::ECONNREFUSED, Errno::ECONNRESET
        sleep 0.05
      end
    end
  end

  def untrusted_certificate
    key = OpenSSL::PKey::RSA.new(2048)
    name = OpenSSL::X509::Name.parse('/CN=127.0.0.1')
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = name
    cert.issuer = name
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new
    factory.subject_certificate = cert
    factory.issuer_certificate = cert
    cert.add_extension(factory.create_extension('subjectAltName', 'IP:127.0.0.1', false))
    cert.add_extension(factory.create_extension('basicConstraints', 'CA:FALSE', true))
    cert.sign(key, OpenSSL::Digest::SHA256.new)
    [key, cert]
  end
end
