import Foundation
import CoreFoundation

private enum StatsWire {
    static func object(_ data:Data)throws->[String:Any] {
        guard data.count<=2*1024*1024,let value=try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw WorkerError.invalid("Invalid statistics response")
        }
        return value
    }
    static func integer(_ value:Any?)->Int? {
        if let s=value as? String {return Int(s)}
        guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID() else{return nil}
        return Int(n.stringValue) ?? Int(exactly:n.doubleValue)
    }
    static func number(_ value:Any?)->Double? {
        if let s=value as? String {return Double(s).flatMap{$0.isFinite ? $0 : nil}}
        guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.isFinite else{return nil}
        return n.doubleValue
    }
    static func normalize(_ row:inout [String:Any],integers:[String],numbers:[String]) {
        for key in integers {if let n=integer(row[key]) {row[key]=n}}
        for key in numbers {if let n=number(row[key]) {row[key]=n}}
    }
    static func queue(_ data:Data)throws->[String:Any] {
        var row=try object(data)
        normalize(&row,integers:["queued","free_queued","workers_online","priority_queued","free_running","priority_running"],numbers:["timestamp"])
        return row
    }
}

/// Public aggregate response from GET /api/v1/stats (no authentication).
public struct GarlicStatsSnapshot:Codable,Sendable {
    public struct Totals:Codable,Sendable {
        public let done:Int
        public let failed:Int
        public let rate:String
        public let spm:Double
        public let total:Int
        public let saveSubmissionsPerMin:Double?
        public let pprSubmissionsPerMin:Double?
        enum CodingKeys:String,CodingKey {
            case done,failed,rate,spm,total
            case saveSubmissionsPerMin="save_submissions_per_min",pprSubmissionsPerMin="ppr_submissions_per_min"
        }
    }
    public struct Operation:Codable,Identifiable,Sendable {
        public let operation:String
        public let done:String
        public let failed:String
        public let rate:String
        public let total:String
        public var id:String {operation}
        public var doneCount:Int {Int(done) ?? 0}
        public var failedCount:Int {Int(failed) ?? 0}
        public var totalCount:Int {Int(total) ?? 0}
    }
    public let queued:Int
    public let freeQueued:Int?
    public let freeQueueClosed:Bool?
    public let priorityQueued:Int?
    public let freeRunning:Int?
    public let priorityRunning:Int?
    public let workersOnline:Int
    public let onlineNow:Int
    public let totalUsers:Int
    public let usersPerDay:Double
    public let wau:Int
    public let weeklyJobs:Int
    public let stats:Totals
    public var saveSubmissionsPerMin:Double? {stats.saveSubmissionsPerMin}
    public var pprSubmissionsPerMin:Double? {stats.pprSubmissionsPerMin}
    public let opStats:[Operation]
    public let timestamp:Double
    public var updatedAt:Date {Date(timeIntervalSince1970:timestamp)}
    enum CodingKeys:String,CodingKey {
        case queued,freeQueued="free_queued",freeQueueClosed="free_queue_closed",workersOnline="workers_online",onlineNow="online_now",totalUsers="total_users"
        case priorityQueued="priority_queued",freeRunning="free_running",priorityRunning="priority_running"
        case usersPerDay="users_per_day",wau,weeklyJobs="weekly_jobs",stats,opStats="op_stats",timestamp
    }
    public static func parse(_ data:Data)throws->Self {
        var row=try StatsWire.queue(data)
        StatsWire.normalize(&row,integers:["online_now","total_users","wau","weekly_jobs"],numbers:["users_per_day"])
        if var totals=row["stats"] as? [String:Any] {
            for key in ["save_submissions_per_min","ppr_submissions_per_min"] where totals[key]==nil || totals[key] is NSNull {
                if let value=row[key] {totals[key]=value}
            }
            StatsWire.normalize(&totals,integers:["done","failed","total"],numbers:["spm","save_submissions_per_min","ppr_submissions_per_min"])
            row["stats"]=totals
        }
        if let operations=row["op_stats"] as? [[String:Any]] {
            row["op_stats"]=operations.map { original in
                var op=original
                for key in ["done","failed","total"] {if let n=StatsWire.integer(op[key]) {op[key]=String(n)}}
                return op
            }
        }
        let result=try JSONDecoder().decode(Self.self,from:JSONSerialization.data(withJSONObject:row))
        func validRate(_ rate:String)->Bool {
            guard rate.hasSuffix("%"),let n=Double(rate.dropLast()),n.isFinite else{return false}
            return (0...100).contains(n)
        }
        guard [result.queued,result.workersOnline,result.onlineNow,result.totalUsers,result.wau,result.weeklyJobs,
               result.stats.done,result.stats.failed,result.stats.total].allSatisfy({$0>=0}),
              [result.freeQueued,result.priorityQueued,result.freeRunning,result.priorityRunning].compactMap({$0}).allSatisfy({$0>=0}),
              result.stats.done<=result.stats.total,result.stats.failed<=result.stats.total,
              result.usersPerDay.isFinite,result.usersPerDay>=0,result.stats.spm.isFinite,result.stats.spm>=0,
              [result.saveSubmissionsPerMin,result.pprSubmissionsPerMin].compactMap({$0}).allSatisfy({$0.isFinite && $0>=0}),
              result.timestamp.isFinite,result.timestamp>0,validRate(result.stats.rate),
              result.opStats.count<=100 else {throw WorkerError.invalid("Invalid statistics response")}
        var seen=Set<String>()
        for op in result.opStats {
            guard !op.operation.isEmpty,op.operation.utf8.count<=80,seen.insert(op.operation).inserted,
                  let done=Int(op.done),let failed=Int(op.failed),let total=Int(op.total),
                  done>=0,failed>=0,total>=0,done<=total,failed<=total,validRate(op.rate) else {
                throw WorkerError.invalid("Invalid operation statistics")
            }
        }
        return result
    }
}

/// The hosted free queue has a shared limit, not a per-user save limit.
public enum FreeQueuePolicy {
    public static let limit=500
    public static let highTrafficThreshold=400
    /// Poll faster near capacity, but back off when the service fails.
    public static func refreshInterval(count:Int?,failed:Bool)->TimeInterval {
        if failed {return 20}
        if let count,count>=highTrafficThreshold {return 10}
        return 15
    }
    public static let fullMessage="Free queue is full (500 jobs). Wait until the queue drops below 500 or use Priority. Your saves are kept."
    public static func freshCount(_ freeQueued:Int?,timestamp:Date,now:Date)->Int? {
        let age=now.timeIntervalSince(timestamp)
        guard age.isFinite,age>=(-5),age<=60,let freeQueued,freeQueued>=0 else{return nil}
        return freeQueued
    }
    public static let closedMessage="Free queue closed. New free jobs are paused. Your saves and accepted jobs are kept."
    public static func freshClosure(_ closed:Bool?,timestamp:Date,now:Date)->Bool? {
        guard freshCount(0,timestamp:timestamp,now:now) != nil else{return nil}
        return closed
    }
    public static func capacityBlocked(freeCount:Int?,closed:Bool?=nil)->Bool {
        closed ?? (freeCount.map{$0>=limit} ?? false)
    }
    public static func blocksNew(freeQueued:Int?,timestamp:Date,now:Date,priority:Bool,closed:Bool?=nil)->Bool {
        !priority && capacityBlocked(freeCount:freshCount(freeQueued,timestamp:timestamp,now:now),closed:freshClosure(closed,timestamp:timestamp,now:now))
    }
    /// Only a new official hosted transfer is gated by free queue capacity.
    /// Do not use this to cancel or gate completion of an existing session.
    public static func blocksNewTransfer(official:Bool,local:Bool,freeCount:Int?,priority:Bool,closed:Bool?=nil)->Bool {
        official && !local && !priority && capacityBlocked(freeCount:freeCount,closed:closed)
    }
}

/// Aggregate load is a conservative signal, not a PPR-specific ETA.
/// Never use stale or future-dated snapshots to block a transfer.
public enum TransferOraclePreflight {
    public enum Decision:Equatable,Sendable {case unknown,ready,warn,deferTransfer}
    public static func decision(queued:Int,workers:Int,timestamp:Date,now:Date,priority:Bool=false)->Decision {
        let age=now.timeIntervalSince(timestamp)
        guard age.isFinite,age>=(-5),age<=60,queued>=0,workers>=0 else{return .unknown}
        if workers==0 {return .deferTransfer}
        if priority {return .ready}
        if queued>=300 {return .deferTransfer}
        if queued>=100 {return .warn}
        return .ready
    }
}

/// Transfer preflight needs only the documented aggregate queue counters and
/// snapshot timestamp, not unrelated dashboard/user/operation statistics.
public struct TransferOracleQueueSnapshot:Decodable,Sendable {
    public let queued:Int
    public let freeQueued:Int?
    public let freeQueueClosed:Bool?
    public let workersOnline:Int
    public let timestamp:Double
    private enum CodingKeys:String,CodingKey {
        case queued,freeQueued="free_queued",freeQueueClosed="free_queue_closed",workersOnline="workers_online",timestamp
    }
    public var updatedAt:Date {Date(timeIntervalSince1970:timestamp)}
    public static func parse(_ data:Data)throws->Self {
        let row=try StatsWire.queue(data)
        let result=try JSONDecoder().decode(Self.self,from:JSONSerialization.data(withJSONObject:row))
        guard result.queued>=0,result.workersOnline>=0,result.freeQueued.map({$0>=0}) ?? true,result.timestamp.isFinite,result.timestamp>0 else {
            throw WorkerError.invalid("Invalid GarlicSaves queue statistics.")
        }
        return result
    }
}
