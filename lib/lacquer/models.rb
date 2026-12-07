require_relative 'time_util'

module Lacquer
  # 工序类型与中文标签
  OP_KINDS = {
    'coat' => '髹涂',
    'grind' => '打磨',
    'polish' => '推光',
    'gold' => '描金',
    'pearl' => '螺钿镶嵌',
    'inspect' => '验漆'
  }.freeze

  OP_STATUSES = %w[pending scheduled ready in_progress done blocked].freeze

  # 温湿度实测记录（荫房/作坊环境，可按 zone 区分房间）
  class EnvironmentReading
    attr_accessor :id, :at, :temp_c, :rh, :zone, :source

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @at = TimeUtil.parse(attrs[:at] || attrs['at']) || attrs[:time]
      @temp_c = (attrs[:temp_c] || attrs['temp_c']).to_f
      @rh = (attrs[:rh] || attrs['rh']).to_f
      @zone = attrs[:zone] || attrs['zone'] || 'yinfang'
      @source = attrs[:source] || attrs['source'] || 'manual'
    end

    def matches_zone?(zone)
      zone.nil? || @zone.nil? || @zone.to_s.empty? || @zone == zone
    end

    def to_h
      { id: @id, at: TimeUtil.iso(@at), temp_c: @temp_c, rh: @rh, zone: @zone, source: @source }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 师傅的指触/目视干固检查记录
  class CureCheck
    attr_accessor :id, :at, :stage, :checker, :note

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @at = TimeUtil.parse(attrs[:at] || attrs['at']) || Time.now
      @stage = (attrs[:stage] || attrs['stage']).to_s
      @checker = attrs[:checker] || attrs['checker'] || '师傅'
      @note = attrs[:note] || attrs['note']
    end

    def to_h
      { id: @id, at: TimeUtil.iso(@at), stage: @stage, checker: @checker, note: @note }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 一件器物上的一道漆层。厚度不同、温湿度经历不同，干固速度各自计算。
  class Layer
    attr_accessor :id, :position, :name, :lacquer, :thickness_um,
                  :temp_c, :rh, :zone,
                  :applied_at, :planned_at,
                  :coat_labor_hours, :coat_gate, :cure_scale,
                  :checks, :note, :source_change_id, :replaces_layer_id, :after_op_ids

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @position = (attrs[:position] || attrs['position'] || 0).to_i
      @name = attrs[:name] || attrs['name'] || "第#{@position}道漆"
      @lacquer = attrs[:lacquer] || attrs['lacquer'] || '天然大漆'
      @thickness_um = (attrs[:thickness_um] || attrs['thickness_um'] || 60).to_f
      @temp_c = attrs.key?(:temp_c) || attrs.key?('temp_c') ? (attrs[:temp_c] || attrs['temp_c']).to_f : nil
      @rh = attrs.key?(:rh) || attrs.key?('rh') ? (attrs[:rh] || attrs['rh']).to_f : nil
      @zone = attrs[:zone] || attrs['zone'] || 'yinfang'
      @applied_at = TimeUtil.parse(attrs[:applied_at] || attrs['applied_at'])
      @planned_at = TimeUtil.parse(attrs[:planned_at] || attrs['planned_at'])
      @coat_labor_hours = (attrs[:coat_labor_hours] || attrs['coat_labor_hours'] || 1.5).to_f
      # 涂下一道漆前要求本层达到的干固阶段。默认 hard（完全干透），
      # 这是防止“没干透就涂下一层→起皱”的保守作坊规矩；特殊湿叠工艺可设 tack_free。
      @coat_gate = (attrs[:coat_gate] || attrs['coat_gate'] || 'hard').to_s
      @cure_scale = attrs[:cure_scale] || attrs['cure_scale']
      @cure_scale = @cure_scale.to_f if @cure_scale
      @checks = Array(attrs[:checks] || attrs['checks']).map { |c| CureCheck.from_h(c) }
      @note = attrs[:note] || attrs['note']
      @source_change_id = attrs[:source_change_id] || attrs['source_change_id']
      @replaces_layer_id = attrs[:replaces_layer_id] || attrs['replaces_layer_id']
      @after_op_ids = Array(attrs[:after_op_ids] || attrs['after_op_ids'])
    end

    def applied?
      !@applied_at.nil?
    end

    def start_time
      @applied_at || @planned_at
    end

    # 师傅确认过的某阶段实测时刻（取最早一条）
    def observed_at(stage)
      @checks.select { |c| c.stage == stage.to_s }.map(&:at).compact.min
    end

    def add_check(check)
      @checks << check
    end

    def to_h
      {
        id: @id, position: @position, name: @name, lacquer: @lacquer,
        thickness_um: @thickness_um, temp_c: @temp_c, rh: @rh, zone: @zone,
        applied_at: TimeUtil.iso(@applied_at), planned_at: TimeUtil.iso(@planned_at),
        coat_labor_hours: @coat_labor_hours, coat_gate: @coat_gate,
        cure_scale: @cure_scale, checks: @checks.map(&:to_h), note: @note,
        source_change_id: @source_change_id, replaces_layer_id: @replaces_layer_id,
        after_op_ids: @after_op_ids
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 一道可排程工序（打磨/推光/描金/螺钿……；髹漆本身由 Layer 承载）
  class Operation
    attr_accessor :id, :kind, :title, :layer_id, :window_layer_id, :stage_layer_id,
                  :requires_stage, :all_layers, :duration_hours, :after_op_ids,
                  :status, :scheduled_start, :scheduled_end,
                  :actual_start, :actual_end, :assignee, :note, :meta,
                  :remediation_id, :change_id

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @kind = (attrs[:kind] || attrs['kind'] || 'inspect').to_s
      @title = attrs[:title] || attrs['title'] || OP_KINDS[@kind] || @kind
      @layer_id = attrs[:layer_id] || attrs['layer_id']
      @window_layer_id = attrs[:window_layer_id] || attrs['window_layer_id']
      @stage_layer_id = attrs[:stage_layer_id] || attrs['stage_layer_id']
      @requires_stage = attrs[:requires_stage] || attrs['requires_stage']
      @all_layers = attrs[:all_layers] == true || attrs['all_layers'] == true
      @duration_hours = (attrs[:duration_hours] || attrs['duration_hours'] || 2.0).to_f
      @after_op_ids = Array(attrs[:after_op_ids] || attrs['after_op_ids'])
      @status = attrs[:status] || attrs['status'] || 'pending'
      @scheduled_start = TimeUtil.parse(attrs[:scheduled_start] || attrs['scheduled_start'])
      @scheduled_end = TimeUtil.parse(attrs[:scheduled_end] || attrs['scheduled_end'])
      @actual_start = TimeUtil.parse(attrs[:actual_start] || attrs['actual_start'])
      @actual_end = TimeUtil.parse(attrs[:actual_end] || attrs['actual_end'])
      @assignee = attrs[:assignee] || attrs['assignee']
      @note = attrs[:note] || attrs['note']
      @meta = attrs[:meta] || attrs['meta'] || {}
      @remediation_id = attrs[:remediation_id] || attrs['remediation_id']
      @change_id = attrs[:change_id] || attrs['change_id']
    end

    def done?
      @status == 'done'
    end

    def in_progress?
      @status == 'in_progress'
    end

    def window_op?
      %w[gold pearl].include?(@kind)
    end

    def to_h
      {
        id: @id, kind: @kind, kind_label: OP_KINDS[@kind] || @kind, title: @title,
        layer_id: @layer_id, window_layer_id: @window_layer_id, stage_layer_id: @stage_layer_id,
        requires_stage: @requires_stage, all_layers: @all_layers, duration_hours: @duration_hours,
        after_op_ids: @after_op_ids, status: @status,
        scheduled_start: TimeUtil.iso(@scheduled_start), scheduled_end: TimeUtil.iso(@scheduled_end),
        actual_start: TimeUtil.iso(@actual_start), actual_end: TimeUtil.iso(@actual_end),
        assignee: @assignee, note: @note, meta: @meta,
        remediation_id: @remediation_id, change_id: @change_id
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 客户变更（如追加更复杂的螺钿图案）
  class ChangeRequest
    attr_accessor :id, :order_id, :artifact_id, :kind, :title, :pattern,
                  :created_at, :status, :decision_id, :note

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @order_id = attrs[:order_id] || attrs['order_id']
      @artifact_id = attrs[:artifact_id] || attrs['artifact_id']
      @kind = attrs[:kind] || attrs['kind'] || 'pattern_expansion'
      @title = attrs[:title] || attrs['title'] || '客户追加图案'
      @pattern = attrs[:pattern] || attrs['pattern'] || {}
      @created_at = TimeUtil.parse(attrs[:created_at] || attrs['created_at']) || Time.now
      @status = attrs[:status] || attrs['status'] || 'open'
      @decision_id = attrs[:decision_id] || attrs['decision_id']
      @note = attrs[:note] || attrs['note']
    end

    def to_h
      {
        id: @id, order_id: @order_id, artifact_id: @artifact_id, kind: @kind, title: @title,
        pattern: @pattern, created_at: TimeUtil.iso(@created_at), status: @status,
        decision_id: @decision_id, note: @note
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 师傅裁定选项（服务只给算清楚的利弊，决定权在师傅）
  class DecisionOption
    attr_accessor :key, :label, :description, :impact

    def initialize(attrs = {})
      @key = attrs[:key] || attrs['key']
      @label = attrs[:label] || attrs['label']
      @description = attrs[:description] || attrs['description']
      @impact = attrs[:impact] || attrs['impact'] || {}
    end

    def to_h
      { key: @key, label: @label, description: @description, impact: @impact }
    end

    def self.from_h(h)
      new(h)
    end
  end

  class Decision
    attr_accessor :id, :order_id, :change_id, :question, :options,
                  :status, :choice, :decider, :note, :created_at, :decided_at

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @order_id = attrs[:order_id] || attrs['order_id']
      @change_id = attrs[:change_id] || attrs['change_id']
      @question = attrs[:question] || attrs['question']
      @options = Array(attrs[:options] || attrs['options']).map { |o| o.is_a?(DecisionOption) ? o : DecisionOption.from_h(o) }
      @status = attrs[:status] || attrs['status'] || 'pending'
      @choice = attrs[:choice] || attrs['choice']
      @decider = attrs[:decider] || attrs['decider']
      @note = attrs[:note] || attrs['note']
      @created_at = TimeUtil.parse(attrs[:created_at] || attrs['created_at']) || Time.now
      @decided_at = TimeUtil.parse(attrs[:decided_at] || attrs['decided_at'])
    end

    def pending?
      @status == 'pending'
    end

    def option(key)
      @options.find { |o| o.key == key.to_s }
    end

    def to_h
      {
        id: @id, order_id: @order_id, change_id: @change_id, question: @question,
        options: @options.map(&:to_h), status: @status, choice: @choice,
        decider: @decider, note: @note, created_at: TimeUtil.iso(@created_at),
        decided_at: TimeUtil.iso(@decided_at)
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 窗口错过后的返工方案（磨掉→补髹→重新卡窗口）
  class Remediation
    attr_accessor :id, :order_id, :artifact_id, :reason, :operation_id, :layer_id,
                  :created_at, :status, :delay_hours, :summary

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @order_id = attrs[:order_id] || attrs['order_id']
      @artifact_id = attrs[:artifact_id] || attrs['artifact_id']
      @reason = attrs[:reason] || attrs['reason'] || 'window_closed'
      @operation_id = attrs[:operation_id] || attrs['operation_id']
      @layer_id = attrs[:layer_id] || attrs['layer_id']
      @created_at = TimeUtil.parse(attrs[:created_at] || attrs['created_at']) || Time.now
      @status = attrs[:status] || attrs['status'] || 'active'
      @delay_hours = attrs[:delay_hours] || attrs['delay_hours']
      @summary = attrs[:summary] || attrs['summary']
    end

    def to_h
      {
        id: @id, order_id: @order_id, artifact_id: @artifact_id, reason: @reason,
        operation_id: @operation_id, layer_id: @layer_id,
        created_at: TimeUtil.iso(@created_at), status: @status,
        delay_hours: @delay_hours, delay_cn: TimeUtil.cn_duration(@delay_hours), summary: @summary
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  # 质量缺陷记录（起皱、蹭花、嵌件脱落……）
  class Defect
    attr_accessor :id, :kind, :severity, :layer_id, :reported_at,
                  :description, :cause, :status

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @kind = attrs[:kind] || attrs['kind'] || 'wrinkle'
      @severity = attrs[:severity] || attrs['severity'] || 'major'
      @layer_id = attrs[:layer_id] || attrs['layer_id']
      @reported_at = TimeUtil.parse(attrs[:reported_at] || attrs['reported_at']) || Time.now
      @description = attrs[:description] || attrs['description']
      @cause = attrs[:cause] || attrs['cause']
      @status = attrs[:status] || attrs['status'] || 'open'
    end

    def to_h
      {
        id: @id, kind: @kind, severity: @severity, layer_id: @layer_id,
        reported_at: TimeUtil.iso(@reported_at), description: @description,
        cause: @cause, status: @status
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  class Artifact
    attr_accessor :id, :order_id, :name, :layers, :operations

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @order_id = attrs[:order_id] || attrs['order_id']
      @name = attrs[:name] || attrs['name'] || '器物'
      @layers = Array(attrs[:layers] || attrs['layers']).map { |l| l.is_a?(Layer) ? l : Layer.from_h(l) }
      @operations = Array(attrs[:operations] || attrs['operations']).map { |o| o.is_a?(Operation) ? o : Operation.from_h(o) }
    end

    def layer(id)
      @layers.find { |l| l.id == id }
    end

    def operation(id)
      @operations.find { |o| o.id == id }
    end

    def to_h
      {
        id: @id, order_id: @order_id, name: @name,
        layers: @layers.sort_by(&:position).map(&:to_h),
        operations: @operations.map(&:to_h)
      }
    end

    def self.from_h(h)
      new(h)
    end
  end

  class Order
    attr_accessor :id, :order_no, :customer, :title, :due_at, :status,
                  :created_at, :artifacts, :changes, :decisions, :defects,
                  :remediations, :note

    def initialize(attrs = {})
      @id = attrs[:id] || attrs['id']
      @order_no = attrs[:order_no] || attrs['order_no'] || @id
      @customer = attrs[:customer] || attrs['customer'] || '未知客户'
      @title = attrs[:title] || attrs['title'] || '漆器订单'
      @due_at = TimeUtil.parse(attrs[:due_at] || attrs['due_at'])
      @status = attrs[:status] || attrs['status'] || 'in_progress'
      @created_at = TimeUtil.parse(attrs[:created_at] || attrs['created_at']) || Time.now
      @artifacts = Array(attrs[:artifacts] || attrs['artifacts']).map { |a| a.is_a?(Artifact) ? a : Artifact.from_h(a) }
      @changes = Array(attrs[:changes] || attrs['changes']).map { |c| c.is_a?(ChangeRequest) ? c : ChangeRequest.from_h(c) }
      @decisions = Array(attrs[:decisions] || attrs['decisions']).map { |d| d.is_a?(Decision) ? d : Decision.from_h(d) }
      @defects = Array(attrs[:defects] || attrs['defects']).map { |d| d.is_a?(Defect) ? d : Defect.from_h(d) }
      @remediations = Array(attrs[:remediations] || attrs['remediations']).map { |r| r.is_a?(Remediation) ? r : Remediation.from_h(r) }
      @note = attrs[:note] || attrs['note']
    end

    def artifact(id)
      @artifacts.find { |a| a.id == id }
    end

    def all_operations
      @artifacts.flat_map(&:operations)
    end

    def find_operation(id)
      @artifacts.each do |a|
        op = a.operation(id)
        return op if op
      end
      nil
    end

    def find_layer(id)
      @artifacts.each do |a|
        l = a.layer(id)
        return l if l
      end
      nil
    end

    def find_decision(id)
      @decisions.find { |d| d.id == id }
    end

    def to_h
      {
        id: @id, order_no: @order_no, customer: @customer, title: @title,
        due_at: TimeUtil.iso(@due_at), status: @status, created_at: TimeUtil.iso(@created_at),
        artifacts: @artifacts.map(&:to_h),
        changes: @changes.map(&:to_h), decisions: @decisions.map(&:to_h),
        defects: @defects.map(&:to_h), remediations: @remediations.map(&:to_h), note: @note
      }
    end

    def self.from_h(h)
      new(h)
    end
  end
end
