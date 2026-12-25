------------------------------ MODULE Restock ------------------------------
(***************************************************************************)
(* 日用品自動補充（1品目）の有界モデル。                                   *)
(*                                                                         *)
(* 実コードとの対応（True to the code）:                                   *)
(*   META / RESTOCK# / LOCK  … src/household_restock/keys.py               *)
(*   占有 Put / 解放条件     … occupancy.py, handler.py                    *)
(*   補充記録 Put            … statemachine/restock.asl.json PutRestockRequest *)
(*   token 保存              … store_token.py, approval.may_store_token    *)
(*   承認/却下               … decision_api.py, approval.apply_decision    *)
(*   timeout / failed        … ASL MarkTimedOut / MarkFailed               *)
(*   注文 Retry              … order.py, order_lambda.py, ASL PlaceOrder   *)
(*   到着確認と在庫加算      … stock_apply.py, ASL ConfirmArrival/ApplyStock *)
(*   補償順                  … compensation.py, ASL CancelOrder →          *)
(*                             CancelRestockRequest → ReleaseLock          *)
(*                                                                         *)
(* 有界化: 品目 1、Stream イベント 2、到着通知の再試行あり。               *)
(* Bug* 定数は本番では FALSE。壊れた変種の cfg だけ TRUE にする。          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Events,
    InitStock,
    Threshold,
    RestockQty,
    MaxOrderAttempts,
    BugNoLockCondition,
    BugNoStockAppliedGuard,
    BugSkipCompensationRelease

None == "none"

Statuses == {
    "NONE",
    "RECORDED",
    "AWAITING_APPROVAL",
    "APPROVED",
    "REJECTED",
    "TIMED_OUT",
    "FAILED",
    "ORDERING",
    "SHIPPING_WAIT",
    "ARRIVAL_CONFIRMED",
    "COMPLETED",
    "CANCELLED"
}

ApprovalTerminal == {"APPROVED", "REJECTED", "TIMED_OUT", "FAILED"}

Pcs == {
    "Idle",
    "AcquireLock",
    "StartExec",
    "PutRestockRequest",
    "StoreToken",
    "WaitForApproval",
    "MarkTimedOut",
    "MarkFailed",
    "MarkOrdering",
    "PlaceOrder",
    "MarkShippingWait",
    "WaitForDelivery",
    "ChooseDeliveryOutcome",
    "ConfirmArrival",
    "ApplyStock",
    "CancelOrder",
    "CancelRestockRequest",
    "ReleaseLock",
    "Done",
    "Skipped"
}

SettledPcs == {"Idle", "Skipped", "Done"}

VARIABLES
    stock,          \* META.stock
    lockHolders,    \* LOCK 行を保持している eventID の集合（正しくは高々 1）
    lockOwner,      \* LOCK.streamEventId。未占有なら none
    rec,            \* RESTOCK#eventID 行
    pc,             \* ハンドラ + ASL の制御位置
    execStarted,    \* StartExecution 済み（実行名 restock-<item>-<eventID>）
    orderMode,      \* 実行入力 orderFailureMode
    delivery,       \* 実行入力 deliveryOutcome
    fromCompensation, \* ReleaseLock に補償経路から入ったか
    replayApply,    \* 到着通知の重複で ApplyStock を再実行するか
    cancelRetried   \* CancelOrder の再試行を 1 回だけ許す

vars == <<
    stock, lockHolders, lockOwner, rec, pc, execStarted,
    orderMode, delivery, fromCompensation, replayApply, cancelRetried
>>

EmptyRec == [
    present |-> FALSE,
    status |-> "NONE",
    stockApplied |-> FALSE,
    orderCancelled |-> FALSE,
    restockCancelled |-> FALSE,
    orderAttempts |-> 0,
    applyCount |-> 0,
    orderCancelCount |-> 0,
    restockCancelCount |-> 0
]

TypeOK ==
    /\ stock \in Nat
    /\ lockHolders \subseteq Events
    /\ lockOwner \in Events \cup {None}
    /\ rec \in [Events -> [
            present: BOOLEAN,
            status: Statuses,
            stockApplied: BOOLEAN,
            orderCancelled: BOOLEAN,
            restockCancelled: BOOLEAN,
            orderAttempts: 0..MaxOrderAttempts,
            applyCount: 0..3,
            orderCancelCount: 0..3,
            restockCancelCount: 0..3
       ]]
    /\ pc \in [Events -> Pcs]
    /\ execStarted \in [Events -> BOOLEAN]
    /\ orderMode \in [Events -> {"succeed", "transient_once", "permanent"}]
    /\ delivery \in [Events -> {"arrived", "not_arrived"}]
    /\ fromCompensation \in [Events -> BOOLEAN]
    /\ replayApply \in [Events -> BOOLEAN]
    /\ cancelRetried \in [Events -> BOOLEAN]

Init ==
    /\ stock = InitStock
    /\ lockHolders = {}
    /\ lockOwner = None
    /\ rec = [e \in Events |-> EmptyRec]
    /\ pc = [e \in Events |-> "Idle"]
    /\ execStarted = [e \in Events |-> FALSE]
    /\ orderMode = [e \in Events |-> "succeed"]
    /\ delivery = [e \in Events |-> "arrived"]
    /\ fromCompensation = [e \in Events |-> FALSE]
    /\ replayApply = [e \in Events |-> FALSE]
    /\ cancelRetried = [e \in Events |-> FALSE]

(***************************************************************************)
(* handler.py: Streams 判定。evaluate.py の「在庫 ≦ しきい値」だけをモデル化。 *)
(* 品目は 1 つ。META 以外の行は Streams フィルタで届かない前提。             *)
(***************************************************************************)
StreamDeliver(e) ==
    /\ pc[e] = "Idle"
    /\ stock <= Threshold
    /\ \E mode \in {"succeed", "transient_once", "permanent"}:
        \E outcome \in {"arrived", "not_arrived"}:
            /\ orderMode' = [orderMode EXCEPT ![e] = mode]
            /\ delivery' = [delivery EXCEPT ![e] = outcome]
    /\ pc' = [pc EXCEPT ![e] = "AcquireLock"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted,
        fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* occupancy.build_occupancy_put:                                          *)
(*   attribute_not_exists(sk) OR streamEventId = :eid                      *)
(* 同一 eventID の再試行は上書き可。別イベントは ConditionalCheckFailed。   *)
(***************************************************************************)
CanOccupy(e) ==
    \/ BugNoLockCondition
    \/ lockHolders = {}
    \/ lockHolders = {e}
    \/ lockOwner = e

AcquireLockOk(e) ==
    /\ pc[e] = "AcquireLock"
    /\ CanOccupy(e)
    /\ lockHolders' = IF BugNoLockCondition
                         THEN lockHolders \cup {e}
                         ELSE {e}
    /\ lockOwner' = e
    /\ pc' = [pc EXCEPT ![e] = "StartExec"]
    /\ UNCHANGED <<
        stock, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

AcquireLockBusy(e) ==
    /\ pc[e] = "AcquireLock"
    /\ ~CanOccupy(e)
    /\ pc' = [pc EXCEPT ![e] = "Skipped"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted,
        orderMode, delivery, fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* handler.py start_execution。同一 eventID は ExecutionAlreadyExists。     *)
(* 起動失敗でロックを外す経路は、有界モデルでは Start 成功だけを残す。     *)
(***************************************************************************)
StartExecNew(e) ==
    /\ pc[e] = "StartExec"
    /\ ~execStarted[e]
    /\ execStarted' = [execStarted EXCEPT ![e] = TRUE]
    /\ pc' = [pc EXCEPT ![e] = "PutRestockRequest"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

StartExecAlreadyExists(e) ==
    /\ pc[e] = "StartExec"
    /\ execStarted[e]
    \* handler.py: ExecutionAlreadyExists は skip。LOCK は実行中のまま残す。
    /\ pc' = [pc EXCEPT ![e] = "PutRestockRequest"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted,
        orderMode, delivery, fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* ASL PutRestockRequest:                                                  *)
(*   attribute_not_exists(pk) AND attribute_not_exists(sk)                 *)
(* 失敗時は AlreadyRecorded → WaitForApproval。                            *)
(***************************************************************************)
PutRestockRequestNew(e) ==
    /\ pc[e] = "PutRestockRequest"
    /\ ~rec[e].present
    /\ rec' = [rec EXCEPT ![e] = [
            EmptyRec EXCEPT !.present = TRUE, !.status = "RECORDED"
       ]]
    /\ pc' = [pc EXCEPT ![e] = "StoreToken"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

PutRestockRequestExists(e) ==
    /\ pc[e] = "PutRestockRequest"
    /\ rec[e].present
    /\ pc' = [pc EXCEPT ![e] = "StoreToken"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* store_token.py + approval.may_store_token:                              *)
(*   RECORDED / AWAITING なら AWAITING_APPROVAL。終端なら ALREADY_TERMINAL。 *)
(***************************************************************************)
StoreTokenOk(e) ==
    /\ pc[e] = "StoreToken"
    /\ rec[e].status \in {"RECORDED", "AWAITING_APPROVAL"}
    /\ rec' = [rec EXCEPT ![e].status = "AWAITING_APPROVAL"]
    /\ pc' = [pc EXCEPT ![e] = "WaitForApproval"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

StoreTokenAlreadyTerminal(e) ==
    /\ pc[e] = "StoreToken"
    /\ rec[e].status \in ApprovalTerminal
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* decision_api.py: 状態を先に条件付き更新してから callback。               *)
(* ASL WaitForApproval: 成功 → MarkOrdering、ApprovalRejected → ReleaseLock *)
(***************************************************************************)
DecideApprove(e) ==
    /\ pc[e] = "WaitForApproval"
    /\ rec[e].status = "AWAITING_APPROVAL"
    /\ rec' = [rec EXCEPT ![e].status = "APPROVED"]
    /\ pc' = [pc EXCEPT ![e] = "MarkOrdering"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

DecideReject(e) ==
    /\ pc[e] = "WaitForApproval"
    /\ rec[e].status = "AWAITING_APPROVAL"
    /\ rec' = [rec EXCEPT ![e].status = "REJECTED"]
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* ASL MarkTimedOut / MarkFailed:                                          *)
(*   ConditionExpression: #s = AWAITING OR #s = RECORDED                   *)
(*   条件不一致でも Catch して ReleaseLock。                               *)
(***************************************************************************)
TimeoutFire(e) ==
    /\ pc[e] = "WaitForApproval"
    /\ pc' = [pc EXCEPT ![e] = "MarkTimedOut"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

MarkTimedOutOk(e) ==
    /\ pc[e] = "MarkTimedOut"
    /\ rec[e].status \in {"AWAITING_APPROVAL", "RECORDED"}
    /\ rec' = [rec EXCEPT ![e].status = "TIMED_OUT"]
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

MarkTimedOutConflict(e) ==
    /\ pc[e] = "MarkTimedOut"
    /\ rec[e].status \notin {"AWAITING_APPROVAL", "RECORDED"}
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

UnexpectedFail(e) ==
    /\ pc[e] = "WaitForApproval"
    /\ pc' = [pc EXCEPT ![e] = "MarkFailed"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

MarkFailedOk(e) ==
    /\ pc[e] = "MarkFailed"
    /\ rec[e].status \in {"AWAITING_APPROVAL", "RECORDED"}
    /\ rec' = [rec EXCEPT ![e].status = "FAILED"]
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

MarkFailedConflict(e) ==
    /\ pc[e] = "MarkFailed"
    /\ rec[e].status \notin {"AWAITING_APPROVAL", "RECORDED"}
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* ASL MarkOrdering: APPROVED → ORDERING。失敗時は Catch → CancelOrder。   *)
(***************************************************************************)
MarkOrderingOk(e) ==
    /\ pc[e] = "MarkOrdering"
    /\ rec[e].status = "APPROVED"
    /\ rec' = [rec EXCEPT ![e].status = "ORDERING"]
    /\ pc' = [pc EXCEPT ![e] = "PlaceOrder"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

MarkOrderingFail(e) ==
    /\ pc[e] = "MarkOrdering"
    /\ rec[e].status # "APPROVED"
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* order_lambda.py: ADD orderAttempts のあと evaluate_order_attempt。       *)
(* ASL PlaceOrder Retry MaxAttempts=2 → 最大 3 試行。                      *)
(* permanent は即 Catch。transient_once は 1 回目だけ失敗。                 *)
(***************************************************************************)
PlaceOrder(e) ==
    /\ pc[e] = "PlaceOrder"
    /\ rec[e].orderAttempts < MaxOrderAttempts
    /\ LET n == rec[e].orderAttempts + 1
           transientFail == orderMode[e] = "transient_once" /\ n = 1
           permanentFail == orderMode[e] = "permanent"
       IN
         /\ rec' = [rec EXCEPT ![e].orderAttempts = n]
         /\ pc' = [pc EXCEPT ![e] =
                IF permanentFail THEN "CancelOrder"
                ELSE IF transientFail /\ n < MaxOrderAttempts THEN "PlaceOrder"
                ELSE IF transientFail THEN "CancelOrder"
                ELSE "MarkShippingWait"]
         /\ fromCompensation' = [fromCompensation EXCEPT ![e] =
                IF permanentFail \/ (transientFail /\ n >= MaxOrderAttempts)
                   THEN TRUE
                   ELSE fromCompensation[e]]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* ASL MarkShippingWait: ORDERING → SHIPPING_WAIT。失敗は CancelOrder。    *)
(***************************************************************************)
MarkShippingWaitOk(e) ==
    /\ pc[e] = "MarkShippingWait"
    /\ rec[e].status = "ORDERING"
    /\ rec' = [rec EXCEPT ![e].status = "SHIPPING_WAIT"]
    /\ pc' = [pc EXCEPT ![e] = "WaitForDelivery"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

MarkShippingWaitFail(e) ==
    /\ pc[e] = "MarkShippingWait"
    /\ rec[e].status # "ORDERING"
    /\ pc' = [pc EXCEPT ![e] = "CancelOrder"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

WaitForDeliveryDone(e) ==
    /\ pc[e] = "WaitForDelivery"
    /\ pc' = [pc EXCEPT ![e] = "ChooseDeliveryOutcome"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

ChooseNotArrived(e) ==
    /\ pc[e] = "ChooseDeliveryOutcome"
    /\ delivery[e] = "not_arrived"
    /\ pc' = [pc EXCEPT ![e] = "CancelOrder"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

ChooseArrived(e) ==
    /\ pc[e] = "ChooseDeliveryOutcome"
    /\ delivery[e] = "arrived"
    /\ pc' = [pc EXCEPT ![e] = "ConfirmArrival"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* ASL ConfirmArrival: SHIPPING_WAIT → ARRIVAL_CONFIRMED。                 *)
(* 既に確認済みなら Catch して ApplyStock（冪等加算へ）。                   *)
(***************************************************************************)
ConfirmArrivalOk(e) ==
    /\ pc[e] = "ConfirmArrival"
    /\ rec[e].status = "SHIPPING_WAIT"
    /\ rec' = [rec EXCEPT ![e].status = "ARRIVAL_CONFIRMED"]
    /\ pc' = [pc EXCEPT ![e] = "ApplyStock"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

ConfirmArrivalAlready(e) ==
    /\ pc[e] = "ConfirmArrival"
    /\ rec[e].status \in {"ARRIVAL_CONFIRMED", "COMPLETED"}
    /\ pc' = [pc EXCEPT ![e] = "ApplyStock"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

ConfirmArrivalFail(e) ==
    /\ pc[e] = "ConfirmArrival"
    /\ rec[e].status \notin {"SHIPPING_WAIT", "ARRIVAL_CONFIRMED", "COMPLETED"}
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* stock_apply.can_claim_stock_apply と ASL ApplyStock TransactWrite:      *)
(*   attribute_not_exists(stockApplied) AND #s = ARRIVAL_CONFIRMED         *)
(*   成功時 META.stock に ADD restockQty、status=COMPLETED。               *)
(* 失敗時は StockAlreadyApplied → ReleaseLock。在庫は増やさない。           *)
(***************************************************************************)
ApplyStockClaim(e) ==
    /\ pc[e] = "ApplyStock"
    /\ \/ BugNoStockAppliedGuard
       \/ /\ rec[e].status = "ARRIVAL_CONFIRMED"
          /\ ~rec[e].stockApplied
    /\ rec' = [rec EXCEPT
            ![e].stockApplied = TRUE,
            ![e].status = "COMPLETED",
            ![e].applyCount = rec[e].applyCount + 1]
    /\ stock' = stock + RestockQty
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        lockHolders, lockOwner, execStarted, orderMode, delivery, replayApply, cancelRetried
       >>

ApplyStockAlready(e) ==
    /\ pc[e] = "ApplyStock"
    /\ ~BugNoStockAppliedGuard
    /\ \/ rec[e].stockApplied
       \/ rec[e].status # "ARRIVAL_CONFIRMED"
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = FALSE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* 到着通知の重複。memory_store.notify_arrival と ASL の再試行に相当。     *)
(* 完了後にもう一度 ApplyStock し、stockApplied ガードで加算しないことを見る。 *)
(***************************************************************************)
DuplicateArrival(e) ==
    /\ pc[e] = "Done"
    /\ rec[e].status = "COMPLETED"
    /\ ~replayApply[e]
    /\ pc' = [pc EXCEPT ![e] = "ApplyStock"]
    /\ replayApply' = [replayApply EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, cancelRetried
       >>

(***************************************************************************)
(* compensation.py / ASL:                                                  *)
(*   CancelOrder: attribute_not_exists(orderCancelled) OR = false          *)
(*   条件失敗でも CancelRestockRequest へ進む。                            *)
(***************************************************************************)
CancelOrderApply(e) ==
    /\ pc[e] = "CancelOrder"
    /\ ~rec[e].orderCancelled
    /\ rec' = [rec EXCEPT
            ![e].orderCancelled = TRUE,
            ![e].orderCancelCount = rec[e].orderCancelCount + 1]
    /\ pc' = [pc EXCEPT ![e] = "CancelRestockRequest"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

CancelOrderAlready(e) ==
    /\ pc[e] = "CancelOrder"
    /\ rec[e].orderCancelled
    /\ pc' = [pc EXCEPT ![e] = "CancelRestockRequest"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

RetryCancelOrder(e) ==
    /\ pc[e] = "CancelRestockRequest"
    /\ rec[e].orderCancelled
    /\ ~cancelRetried[e]
    /\ cancelRetried' = [cancelRetried EXCEPT ![e] = TRUE]
    /\ pc' = [pc EXCEPT ![e] = "CancelOrder"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply
       >>

(***************************************************************************)
(* CancelRestockRequest: restockCancelled を立て status=CANCELLED。         *)
(* 条件失敗でも ReleaseLock へ進む。                                       *)
(***************************************************************************)
CancelRestockApply(e) ==
    /\ pc[e] = "CancelRestockRequest"
    /\ ~rec[e].restockCancelled
    /\ rec' = [rec EXCEPT
            ![e].restockCancelled = TRUE,
            ![e].status = "CANCELLED",
            ![e].restockCancelCount = rec[e].restockCancelCount + 1]
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

CancelRestockAlready(e) ==
    /\ pc[e] = "CancelRestockRequest"
    /\ rec[e].restockCancelled
    /\ pc' = [pc EXCEPT ![e] = "ReleaseLock"]
    /\ fromCompensation' = [fromCompensation EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        replayApply, cancelRetried
       >>

(***************************************************************************)
(* occupancy.release_condition: streamEventId = :eid のときだけ Delete。    *)
(* 条件不一致は Catch して Done（他人の LOCK は消さない）。                 *)
(***************************************************************************)
ReleaseLockOwn(e) ==
    /\ pc[e] = "ReleaseLock"
    /\ e \in lockHolders
    /\ (BugNoLockCondition \/ lockOwner = e)
    /\ IF BugSkipCompensationRelease /\ fromCompensation[e]
          THEN /\ UNCHANGED <<lockHolders, lockOwner>>
          ELSE /\ lockHolders' = lockHolders \ {e}
               /\ lockOwner' = IF lockOwner = e THEN None ELSE lockOwner
    /\ pc' = [pc EXCEPT ![e] = "Done"]
    /\ UNCHANGED <<
        stock, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

ReleaseLockMiss(e) ==
    /\ pc[e] = "ReleaseLock"
    /\ \/ e \notin lockHolders
       \/ (~BugNoLockCondition /\ lockOwner # e /\ lockOwner # None)
    /\ pc' = [pc EXCEPT ![e] = "Done"]
    /\ UNCHANGED <<
        stock, lockHolders, lockOwner, rec, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

(***************************************************************************)
(* 同一 Stream イベントの再処理。占有条件は同一 eventID を許す。           *)
(* 実行名が一意なので 2 本目の SFN は起動しない。                          *)
(***************************************************************************)
StreamRetry(e) ==
    /\ pc[e] \notin {"Idle", "AcquireLock", "Skipped", "Done"}
    /\ CanOccupy(e)
    /\ lockHolders' = IF BugNoLockCondition
                         THEN lockHolders \cup {e}
                         ELSE {e}
    /\ lockOwner' = e
    /\ UNCHANGED <<
        stock, rec, pc, execStarted, orderMode, delivery,
        fromCompensation, replayApply, cancelRetried
       >>

Terminating ==
    /\ \A e \in Events: pc[e] \in SettledPcs
    /\ UNCHANGED vars

Next ==
    \/ Terminating
    \/ \E e \in Events:
        \/ StreamDeliver(e)
        \/ StreamRetry(e)
        \/ AcquireLockOk(e)
        \/ AcquireLockBusy(e)
        \/ StartExecNew(e)
        \/ StartExecAlreadyExists(e)
        \/ PutRestockRequestNew(e)
        \/ PutRestockRequestExists(e)
        \/ StoreTokenOk(e)
        \/ StoreTokenAlreadyTerminal(e)
        \/ DecideApprove(e)
        \/ DecideReject(e)
        \/ TimeoutFire(e)
        \/ MarkTimedOutOk(e)
        \/ MarkTimedOutConflict(e)
        \/ UnexpectedFail(e)
        \/ MarkFailedOk(e)
        \/ MarkFailedConflict(e)
        \/ MarkOrderingOk(e)
        \/ MarkOrderingFail(e)
        \/ PlaceOrder(e)
        \/ MarkShippingWaitOk(e)
        \/ MarkShippingWaitFail(e)
        \/ WaitForDeliveryDone(e)
        \/ ChooseNotArrived(e)
        \/ ChooseArrived(e)
        \/ ConfirmArrivalOk(e)
        \/ ConfirmArrivalAlready(e)
        \/ ConfirmArrivalFail(e)
        \/ ApplyStockClaim(e)
        \/ ApplyStockAlready(e)
        \/ DuplicateArrival(e)
        \/ CancelOrderApply(e)
        \/ CancelOrderAlready(e)
        \/ RetryCancelOrder(e)
        \/ CancelRestockApply(e)
        \/ CancelRestockAlready(e)
        \/ ReleaseLockOwn(e)
        \/ ReleaseLockMiss(e)

Progress ==
    \E e \in Events:
        \/ StreamDeliver(e)
        \/ AcquireLockOk(e)
        \/ AcquireLockBusy(e)
        \/ StartExecNew(e)
        \/ StartExecAlreadyExists(e)
        \/ PutRestockRequestNew(e)
        \/ PutRestockRequestExists(e)
        \/ StoreTokenOk(e)
        \/ StoreTokenAlreadyTerminal(e)
        \/ DecideApprove(e)
        \/ DecideReject(e)
        \/ TimeoutFire(e)
        \/ MarkTimedOutOk(e)
        \/ MarkTimedOutConflict(e)
        \/ UnexpectedFail(e)
        \/ MarkFailedOk(e)
        \/ MarkFailedConflict(e)
        \/ MarkOrderingOk(e)
        \/ MarkOrderingFail(e)
        \/ PlaceOrder(e)
        \/ MarkShippingWaitOk(e)
        \/ MarkShippingWaitFail(e)
        \/ WaitForDeliveryDone(e)
        \/ ChooseNotArrived(e)
        \/ ChooseArrived(e)
        \/ ConfirmArrivalOk(e)
        \/ ConfirmArrivalAlready(e)
        \/ ConfirmArrivalFail(e)
        \/ ApplyStockClaim(e)
        \/ ApplyStockAlready(e)
        \/ DuplicateArrival(e)
        \/ CancelOrderApply(e)
        \/ CancelOrderAlready(e)
        \/ CancelRestockApply(e)
        \/ CancelRestockAlready(e)
        \/ ReleaseLockOwn(e)
        \/ ReleaseLockMiss(e)

Spec == Init /\ [][Next]_vars /\ WF_vars(Progress)

(***************************************************************************)
(* 不変条件                                                                *)
(***************************************************************************)

\* 同じ品目で LOCK を同時に 2 つ以上持たない。ユーザー価値: 二重注文を防ぐ。
SingleOccupancy ==
    /\ Cardinality(lockHolders) <= 1
    /\ lockHolders = {} <=> lockOwner = None
    /\ lockOwner # None => lockHolders = {lockOwner}

\* 1 補充につき在庫加算は最大 1 回。到着通知の重複でも増えない。
StockAppliedAtMostOnce ==
    /\ \A e \in Events: rec[e].applyCount <= 1
    /\ \A e \in Events: rec[e].stockApplied <=> rec[e].applyCount = 1
    /\ stock = InitStock + RestockQty * Cardinality({e \in Events: rec[e].stockApplied})

\* 補償フラグは高々 1 回。二重取消にならない。
CompensationIdempotent ==
    \A e \in Events:
        /\ rec[e].orderCancelCount <= 1
        /\ rec[e].restockCancelCount <= 1
        /\ rec[e].orderCancelled <=> rec[e].orderCancelCount = 1
        /\ rec[e].restockCancelled <=> rec[e].restockCancelCount = 1
        /\ rec[e].status = "CANCELLED" => rec[e].restockCancelled

\* 終端に達した実行は LOCK を残さない。次の補充を始められる。
TerminalLockReleased ==
    \A e \in Events:
        pc[e] \in {"Done", "Skipped"} => e \notin lockHolders

\* 補償で CANCELLED になったら注文取消も済んでいる。
CompensationOrder ==
    \A e \in Events:
        rec[e].status = "CANCELLED" => rec[e].orderCancelled

AllSettled ==
    \A e \in Events: pc[e] \in SettledPcs

\* 開始した補充は、公平性の下で Done か Skipped に到達する。
EventuallySettled ==
    \A e \in Events: (pc[e] # "Idle") ~> (pc[e] \in {"Done", "Skipped"})

=============================================================================
