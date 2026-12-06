module Wechat
  module Model::Scene
    extend ActiveSupport::Concern

    included do
      attribute :match_value, :string
      attribute :tag_name, :string
      attribute :expire_seconds, :integer, default: 2592000  # 默认: 2592000 ，即 30 天
      attribute :expire_at, :datetime
      attribute :qrcode_ticket, :string
      attribute :qrcode_url, :string
      attribute :uuid, :string, index: true, default: -> { UidUtil.nsec_uuid('SC') }
      attribute :appid, :string, index: true
      attribute :menu_id, :string
      attribute :note, :string
      attribute :state_uuid, :string
      attribute :broadcast_to, :string

      attr_accessor :qrcode_error

      enum :env_version, {
        release: 'release',
        trial: 'trial',
        develop: 'develop'
      }, default: 'release', prefix: true

      enum :aim, {
        login: 'login',
        invite_user: 'invite_user',
        invite_member: 'invite_member',
        invite_contact: 'invite_contact',
        prepayment: 'prepayment',  # 钱包充值场景
        unknown: 'unknown'
      }, default: 'unknown', prefix: true

      belongs_to :organ, class_name: 'Org::Organ', optional: true

      belongs_to :handle, polymorphic: true, optional: true
      belongs_to :app, foreign_key: :appid, primary_key: :appid
      belongs_to :response, foreign_key: [:appid, :match_value], primary_key: [:appid, :match_value], optional: true
      belongs_to :tag, foreign_key: [:appid, :tag_name], primary_key: [:appid, :name], optional: true

      has_many :menu_apps, ->(o) { where(appid: o.appid) }, dependent: :destroy_async
      has_many :menus, -> { roots }, through: :menu_apps
      has_many :requests, ->(o) { where(type: ['Wechat::ScanRequest', 'Wechat::SubscribeRequest'], aim: o.aim, handle_id: o.handle_id, scene_organ_id: o.organ_id) }, primary_key: :appid, foreign_key: :appid

      scope :expired, -> { where(expire_at: ..Time.current) }

      has_one_attached :qrcode
      has_one_attached :secondary_qrcode  # 专门用于小程序的二维码

      before_validation :sync_from_app, if: -> { organ_id.blank? && appid.present? && appid_changed? }
      before_validation :init_match_value, if: -> { new_record? && handle }
      before_validation :init_expire_at, if: -> { expire_seconds.present? && expire_seconds_changed? }
      after_save_commit :to_qrcode!, if: -> { (saved_changes.keys & ['match_value', 'expire_at', 'env_version']).present? }
      after_save_commit :broadcast_to_session, if: -> { saved_change_to_broadcast_to? }
      after_save_commit :refresh_when_expired, if: -> { saved_change_to_expire_at? }
    end

    def sync_from_app
      self.organ_id ||= app.organ_id
    end

    def init_match_value
      self.match_value = "#{aim}_#{handle_id}_#{organ_id}_#{tag_name}"
    end

    def init_expire_at
      self.expire_at = Time.current + expire_seconds
    end

    def init_response
      res = response || build_response
      res.effective_type = 'Wechat::TextReply'
      res.request_types = [
        'Wechat::SubscribeRequest',
        'Wechat::ScanRequest'
      ]
      res.save
      res
    end

    def to_qrcode!
      previous_expire_at = saved_change_to_expire_at&.first

      commit_to_wechat
      self.save!

      if qrcode_error.present?
        # 微信接口不可用时回滚有效期，保证下次点击可以重新生成二维码
        if previous_expire_at.present? && persisted?
          update_column(:expire_at, previous_expire_at)
          # 原二维码已过期则一并清空，避免页面展示失效的二维码
          update_columns(qrcode_ticket: nil, qrcode_url: nil) if previous_expire_at < Time.current
        end
      else
        broadcast_to_session
      end
    end

    def broadcast_to_session
      if broadcast_to.present? && qrcode_url.present?
        SessionChannel.broadcast_to(
          broadcast_to,
          remaining: remaining_seconds,
          data_url: qrcode_data_url
        )
      end
    end

    def qrcode_data_url
      if ['Wechat::ProgramApp', 'Wechat::ProgramAgency'].include?(app.type)
        if qrcode.attached?
          qrcode.url
        else
          qrcode_url
        end
      else
        if qrcode_url
          QrcodeUtil.data_url(self.qrcode_url)
        else
          Rails.logger.debug "Scene:#{id} qrcode nil"
          nil
        end
      end
    end

    def commit_to_wechat
      if ['Wechat::PublicApp', 'Wechat::PublicAgency', 'Wechat::ReadApp'].include? app.type
        get_public_qrcode
      elsif ['Wechat::ProgramApp', 'Wechat::ProgramAgency'].include? app.type
        get_wxa_qrcode
      end
      self
    rescue StandardError => e
      record_qrcode_error "#{e.class}: #{e.message}"
      self
    end

    def get_public_qrcode
      r = if expire_seconds
        app.api.qrcode_create_scene self.match_value, expire_seconds
      else
        app.api.qrcode_create_limit_scene self.match_value
      end

      return record_qrcode_error("微信接口返回错误：#{r['errcode']} #{r['errmsg']}") if wechat_error_response?(r)

      # 接口失败时保留上一次有效的二维码，避免把 ticket/url 清空
      self.qrcode_ticket = r['ticket'] if r['ticket'].present?
      self.qrcode_url = r['url'] if r['url'].present?
      r
    end

    def get_wxa_qrcode
      options = { env_version: env_version }
      if match_value.size > 32
        value = uuid
      else
        value = match_value
      end

      r = app.api.get_wxacode_unlimit(value, **options)
      return record_qrcode_error("微信接口返回错误：#{r['errcode']} #{r['errmsg']}") if wechat_error_response?(r)

      begin
        self.qrcode.attach io: r, filename: "#{match_value}"
      rescue => e
        record_qrcode_error "二维码保存失败：#{e.message}"
      end
      r
    end

    def wechat_error_response?(response)
      response.is_a?(Hash) && response['errcode'].present? && response['errcode'].to_i != 0
    end

    def record_qrcode_error(message)
      self.qrcode_error = message
      Rails.logger.warn "\e[35m Scene:#{id} #{message}\e[0m"
      nil
    end

    def get_secondary_qrcode!
      url = Rails.app.routes.url_for(
        controller: 'print/admin/home',
        action: 'bind',
        host: "demo.#{Rails.app.routes.default_url_options[:host]}"
      )
      if expire_seconds
        expire = { is_expire: true, expire_type: 0, expire_time: expire_at.to_i }
      else
        expire = { is_expire: false }
      end

      r = app.api.generate_url(query: "url=#{ERB::Util.url_encode(url)}", **expire)
      self.qrcode_url = r['url_link']
      self.save
    end

    def program_query
      "path=#{match_value}"
    end

    def get_program_qrcode
      if expire_seconds
        expire = { is_expire: true, expire_type: 0, expire_time: expire_at.to_i }
      else
        expire = { is_expire: false }
      end

      r = app.api.generate_url(query: program_query, **expire)
      self.qrcode_url = r['url_link']
      r
    end

    def expired?(now = Time.current)
      expire_at && expire_at < now
    end

    def remaining_seconds(now = Time.current)
      (expire_at - now).to_i
    end

    def refresh_when_expired
      SceneCleanJob.set(wait_until: expire_at).perform_later(self)
    end

    def check_refresh(now: Time.current, force: false)
      if expired?(now) || force || expire_at.blank?
        self.expire_at = now + expire_seconds
      end
    end

    def sync_menu
      menu_delete
      r = app.api.menu_addconditional menu
      self.menu_id = r['menuid']
      self.save
      r
    end

    def get_menu
      r = app.api.menu
      Array(r['conditionalmenu']).find(&->(i){ i['menuid'].to_s == menu_id })
    end

    def menu_delete
      app.api.menu_delconditional(menu_id) if menu_id.present?
    end

    def had_menus
      menus.as_json
    end

    def menu
      {
        button: app.default_menus + app.within_menus + had_menus,
        matchrule: {
          tag_id: tag.tag_id.to_s
        }
      }
    end

    class_methods do

      def handle_types
        distinct.pluck(:handle_type).compact
      end

    end

  end
end
