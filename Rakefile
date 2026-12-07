# 推光漆器髹涂工序管理服务 · Rake 任务
#   rake test      运行全部 minitest 用例
#   rake demo      运行场景演示
#   rake serve     启动 HTTP 服务（端口可用 PORT=8080 覆盖）
require 'rake'

task :default => :test

desc '运行全部测试（ruby test/run_all.rb）'
task :test do
  ruby = RbConfig.ruby
  sh ruby, '-Ilib', '-Itest', 'test/run_all.rb'
end

desc '运行完整业务场景演示'
task :demo do
  ruby = RbConfig.ruby
  sh ruby, 'bin/lacquer', 'demo'
end

desc '启动 HTTP 服务与工作台'
task :serve do
  ruby = RbConfig.ruby
  sh ruby, 'bin/lacquer', 'serve', ENV['PORT'] || '8080'
end
