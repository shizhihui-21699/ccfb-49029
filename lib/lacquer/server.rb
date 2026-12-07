require 'webrick'
require 'json'
require_relative 'api'
require_relative 'demo'

module Lacquer
  # 基于标准库 WEBrick 的 HTTP 服务，把 Api::Router 接到 HTTP 上，
  # 并在 / 提供作坊当班工作台页面（public/index.html，纯原生 JS）。
  module Server
    module_function

    def default_data_path
      File.expand_path('../../data/workshop.json', __dir__)
    end

    def run(host: '127.0.0.1', port: 8080, data_path: nil, seed: true)
      path = data_path || ENV['LACQUER_DATA'] || default_data_path
      store = Store.new(path: path)
      if seed && store.empty?
        Demo.populate(store, Time.now)
        store.save!
        puts "已写入演示台账：#{path}"
      end

      router = Api::Router.new(store)
      public_dir = File.expand_path('../../public', __dir__)

      logger = WEBrick::Log.new($stderr, WEBrick::Log::WARN)
      begin
        server = WEBrick::HTTPServer.new(
          Port: port, BindAddress: host,
          Logger: logger, AccessLog: []
        )
      rescue Errno::EADDRINUSE
        warn "端口 #{host}:#{port} 已被占用。请换一个端口启动，例如：ruby bin/lacquer serve 18080"
        exit 1
      end

      server.mount_proc '/' do |req, res|
        handle(req, res, router, public_dir)
      end

      trap('INT') { server.shutdown }
      trap('TERM') { server.shutdown }

      puts '=' * 64
      puts '  推光漆器 · 髹涂工序管理服务'
      puts "  工作台：http://#{host}:#{port}/"
      puts "  接口示例：http://#{host}:#{port}/api/workbench"
      puts "  台账文件：#{path}"
      puts '  按 Ctrl+C 停止'
      puts '=' * 64
      server.start
    end

    def handle(req, res, router, public_dir)
      if req.request_method == 'OPTIONS'
        res.status = 204
        set_cors(res)
        return
      end

      path = req.path
      if path == '/' || path == '/index.html'
        file = File.join(public_dir, 'index.html')
        if File.exist?(file)
          res.status = 200
          res['Content-Type'] = 'text/html; charset=utf-8'
          res.body = File.read(file)
          return
        end
      end

      if path.start_with?('/api/')
        query = req.query || {}
        body = {}
        if req.body && !req.body.empty?
          begin
            parsed = JSON.parse(req.body)
            body = parsed.is_a?(Hash) ? parsed : {}
          rescue JSON::ParserError
            write_json(res, 400, { 'error' => 'invalid_json', 'message' => '请求体不是合法 JSON' })
            return
          end
        end

        status, payload = router.handle(req.request_method, path, query, body)
        write_json(res, status, payload)
      else
        res.status = 404
        res['Content-Type'] = 'text/plain; charset=utf-8'
        res.body = 'Not Found: 请访问 / 查看工作台'
      end
    rescue StandardError => e
      write_json(res, 500, { 'error' => 'server_error', 'message' => e.message,
                             'exception' => e.class.name })
    end

    def write_json(res, status, payload)
      res.status = status
      res['Content-Type'] = 'application/json; charset=utf-8'
      set_cors(res)
      res.body = JSON.generate(payload)
    end

    def set_cors(res)
      res['Access-Control-Allow-Origin'] = '*'
      res['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS'
      res['Access-Control-Allow-Headers'] = 'Content-Type'
    end
  end
end
