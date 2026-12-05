class Wechat::ProgramApi
  module Wxaapp
    BASE = 'https://api.weixin.qq.com/cgi-bin/wxaapp/'

    def create_wxa_qrcode(url, path = 'pages/index/index', width = 430)
      post 'createwxaqrcode', path: "#{path}?url=#{ERB::Util.url_encode(url)}", width: width, origin: BASE
    end

  end
end

