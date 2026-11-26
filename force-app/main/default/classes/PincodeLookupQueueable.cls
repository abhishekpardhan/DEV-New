/**
* @File Name          : PincodeLookupQueueable.cls
* @Description        : Looks up Lead pincodes through PropelI and updates Lead assignment and integration transactions
* @Author             : Abhishek
* @Group              : GT
* @Last Modified By   : Abhishek
* @Last Modified On   : 25/11/2026
*==============================================================================
* Ver         Date              Author              Modification
*==============================================================================
* 1.0         28/10/2026        Abhishek            Added class and method Created
* 1.1         25/11/2026        Abhishek            Renamed methods and variables for clarity;
*                                                   pincode endpoint is now only the Named Credential
*                                                   (callout:Propeli_Pincode_API); finalizer renamed to
*                                                   PincodeLookupFinalizer
**/
public without sharing class PincodeLookupQueueable implements Queueable, Database.AllowsCallouts {
    @TestVisible private static final String TOKEN_ENDPOINT = 'callout:Propeli_Token_API/oauth2/token';
    public static final String PINCODE_ENDPOINT = 'callout:Propeli_Pincode_API';
    // Maximum number of transaction IDs placed in each enqueued job.
    public static final Integer BATCH_SIZE = 50;

    @TestVisible private Map<String, String> leadIdByTransactionId;

    public PincodeLookupQueueable(Map<String, String> leadIdByTransactionId) {
        this.leadIdByTransactionId = leadIdByTransactionId.clone();
    }

    // FOUND has one valid area and region; NOT_FOUND has no usable match;
    // ERROR means a token, callout or response problem occurred.
    public enum LookupState { FOUND, NOT_FOUND, ERROR }

    public class LookupResult {
        public LookupState state;
        public String area;
        public String region;
        public String response;
        public Integer statusCode;
        public String error;
    }

    private class TokenResult { public String token; public String error; }

    /**
     * Enqueues transaction IDs in jobs of at most 50.
     * @param leadIdByTransactionId Lead IDs keyed by transaction ID.
     * @param delayMinutes Delay passed to System.enqueueJob.
     */
    public static void enqueueInChunks(Map<String, String> leadIdByTransactionId, Integer delayMinutes) {
        Map<String, String> batch = new Map<String, String>();
        for (String txnId : leadIdByTransactionId.keySet()) {
            batch.put(txnId, leadIdByTransactionId.get(txnId));
            if (batch.size() == BATCH_SIZE) {
                enqueueBatch(batch, delayMinutes);
                batch = new Map<String, String>();
            }
        }
        if (!batch.isEmpty()) enqueueBatch(batch, delayMinutes);
    }

    // Enqueues one job if a Queueable slot is available; otherwise logs the
    // transaction IDs and leaves them Draft.
    private static void enqueueBatch(Map<String, String> batch, Integer delayMinutes) {
        if (Limits.getQueueableJobs() < Limits.getLimitQueueableJobs()) {
            System.enqueueJob(new PincodeLookupQueueable(batch), delayMinutes);
        } else {
            logException('enqueueBatch', 'Queueable limit reached. Draft transactions: '
                + String.join(new List<String>(batch.keySet()), ','));
        }
    }

    /**
     * Processes the transactions. A caught failure is logged and recorded on
     * the Draft transactions; the finalizer covers uncatchable failures.
     */
    public void execute(QueueableContext context) {
        Set<Id> txnIds = new Set<Id>();
        for (String txnId : leadIdByTransactionId.keySet()) txnIds.add((Id) txnId);
        System.attachFinalizer(new PincodeLookupFinalizer(txnIds));
        try {
            processTransactions(txnIds);
        } catch (Exception e) {
            String message = describe(e);
            logException('execute', message);
            try {
                recordJobFailure(txnIds, message);
            } catch (Exception ex) {
                logException('recordJobFailure', ex.getMessage());
            }
        }
    }

    // Looks up pincodes for Draft transactions whose Lead is flagged and still
    // Pending, sharing one OAuth token and one result per distinct pincode,
    // then writes the results back to the Leads and transactions.
    private void processTransactions(Set<Id> txnIds) {
        Integer maxAttempts = Integer.valueOf(Label.Max_Retries);
        List<Integration_Transaction__c> txns = [
            SELECT Id, Record_Id__c, Request__c, No_of_Retries__c, Status__c
            FROM Integration_Transaction__c
            WHERE Id IN :txnIds AND Status__c = 'Draft'
            ORDER BY Id
        ];
        if (txns.isEmpty()) return;

        // Check eligibility before the callouts without holding Lead row locks.
        Set<Id> leadIds = new Set<Id>();
        for (Integration_Transaction__c txn : txns) leadIds.add((Id) txn.Record_Id__c);
        Set<Id> eligibleLeadIds = new Map<Id, Lead>([
            SELECT Id FROM Lead
            WHERE Id IN :leadIds AND Pincode_Lookup_Status__c = 'Pending'
              AND Assign_to_Central_Desk__c = true
        ]).keySet();

        Map<Id, String> pincodeByTxnId = new Map<Id, String>();
        Map<String, LookupResult> lookupByPincode = new Map<String, LookupResult>();
        TokenResult token;
        // One callout is reserved for the shared OAuth token request.
        Integer calloutCapacity = Math.max(0, Limits.getLimitCallouts() - Limits.getCallouts() - 1);
        for (Integration_Transaction__c txn : txns) {
            if (!eligibleLeadIds.contains((Id) txn.Record_Id__c)) continue;
            String pincode = readPincodeFromRequest(txn);
            pincodeByTxnId.put(txn.Id, pincode);
            // Blank pincodes need no callout; repeated pincodes reuse the first result.
            if (String.isBlank(pincode) || lookupByPincode.containsKey(pincode)) continue;
            if (lookupByPincode.size() >= calloutCapacity) {
                lookupByPincode.put(pincode, buildErrorResult('Callout limit reached for this job.'));
                continue;
            }
            if (token == null) token = requestAccessToken();
            lookupByPincode.put(pincode, token.error == null
                ? callPincodeEndpoint(pincode, token.token) : buildErrorResult(token.error));
        }

        // Recheck and lock after the callouts: a Lead unchecked or completed in
        // the meantime is skipped.
        Map<Id, Lead> lockedLeads = new Map<Id, Lead>([
            SELECT Id FROM Lead
            WHERE Id IN :eligibleLeadIds AND Pincode_Lookup_Status__c = 'Pending'
              AND Assign_to_Central_Desk__c = true
            FOR UPDATE
        ]);

        List<Lead> leadUpdates = new List<Lead>();
        // Same index as leadUpdates, so a failed Lead save fails its transaction.
        List<Integration_Transaction__c> txnsForLeadUpdates = new List<Integration_Transaction__c>();
        List<Lead> foundLeads = new List<Lead>();
        for (Integration_Transaction__c txn : txns) {
            if (!lockedLeads.containsKey((Id) txn.Record_Id__c)) {
                txn.Status__c = 'Success';
                txn.Error_Message__c = 'Lead no longer Pending; skipped.';
                continue;
            }
            String pincode = pincodeByTxnId.get(txn.Id);
            LookupResult lookup = String.isBlank(pincode) ? notFoundResult() : lookupByPincode.get(pincode);
            txn.Status_Code__c = lookup.statusCode;
            txn.Response__c = truncateToFieldLength(lookup.response, Integration_Transaction__c.Response__c);

            Lead leadUpdate = new Lead(Id = (Id) txn.Record_Id__c);
            if (String.isNotBlank(pincode)) leadUpdate.PostalCode = pincode;

            if (lookup.state == LookupState.ERROR) {
                Integer retryCount = nextRetryCount(txn);
                txn.Error_Message__c = truncateToFieldLength(lookup.error, Integration_Transaction__c.Error_Message__c);
                if (retryCount < maxAttempts) {
                    // Stays Draft; IntegrationTransactionHandler re-enqueues on the retry bump.
                    txn.No_of_Retries__c = retryCount;
                    continue;
                }
                txn.Status__c = 'Fail';
                assignToCentralDesk(leadUpdate, 'Failed');
            } else if (lookup.state == LookupState.FOUND) {
                txn.Status__c = 'Success';
                leadUpdate.Area__c = lookup.area;
                leadUpdate.Region__c = lookup.region;
                leadUpdate.Pincode_Lookup_Status__c = 'Completed';
                foundLeads.add(leadUpdate);
            } else {
                txn.Status__c = 'Success';
                assignToCentralDesk(leadUpdate, 'Not Found');
            }
            leadUpdates.add(leadUpdate);
            txnsForLeadUpdates.add(txn);
        }

        LeadAssignmentService.assignOwnerByArea(foundLeads);

        Map<String, Set<String>> recordIdsByError = new Map<String, Set<String>>();
        List<Database.SaveResult> leadSaves = updateLeadsSkippingAssignment(leadUpdates);
        for (Integer i = 0; i < leadSaves.size(); i++) {
            if (leadSaves[i].isSuccess()) continue;
            List<String> errors = new List<String>();
            for (Database.Error err : leadSaves[i].getErrors()) {
                errors.add(err.getStatusCode() + ': ' + err.getMessage());
            }
            txnsForLeadUpdates[i].Status__c = 'Fail';
            txnsForLeadUpdates[i].Error_Message__c = truncateToFieldLength(
                'Lead writeback failed for ' + leadUpdates[i].Id + ': ' + String.join(errors, '; '),
                Integration_Transaction__c.Error_Message__c);
        }
        groupSaveErrors(recordIdsByError, 'Lead update', leadUpdates, leadSaves);
        updateTransactions(txns, 'Integration_Transaction update', recordIdsByError);
        insertExceptionLogs('processTransactions', recordIdsByError);
    }

    /**
     * Records a job-level failure on Draft transactions. Transactions below
     * Max_Retries gain one retry; exhausted ones become Fail, and their Leads
     * that are still flagged and Pending become Failed and move to Central Desk.
     * @param txnIds Transaction IDs affected by the failure.
     * @param message Error message stored on the transactions.
     */
    public static void recordJobFailure(Set<Id> txnIds, String message) {
        Integer maxAttempts = Integer.valueOf(Label.Max_Retries);
        List<Integration_Transaction__c> txns = [
            SELECT Id, Record_Id__c, No_of_Retries__c
            FROM Integration_Transaction__c
            WHERE Id IN :txnIds AND Status__c = 'Draft'
        ];
        Set<Id> exhaustedLeadIds = new Set<Id>();
        for (Integration_Transaction__c txn : txns) {
            Integer retryCount = nextRetryCount(txn);
            txn.Error_Message__c = truncateToFieldLength(message, Integration_Transaction__c.Error_Message__c);
            if (retryCount < maxAttempts) {
                txn.No_of_Retries__c = retryCount;
            } else {
                txn.Status__c = 'Fail';
                exhaustedLeadIds.add((Id) txn.Record_Id__c);
            }
        }

        Map<String, Set<String>> recordIdsByError = new Map<String, Set<String>>();
        if (!exhaustedLeadIds.isEmpty()) {
            List<Lead> stuckLeads = [
                SELECT Id FROM Lead
                WHERE Id IN :exhaustedLeadIds AND Pincode_Lookup_Status__c = 'Pending'
                  AND Assign_to_Central_Desk__c = true
            ];
            for (Lead lead : stuckLeads) assignToCentralDesk(lead, 'Failed');
            groupSaveErrors(recordIdsByError, 'Lead retry update', stuckLeads,
                updateLeadsSkippingAssignment(stuckLeads));
        }
        updateTransactions(txns, 'Integration_Transaction retry update', recordIdsByError);
        insertExceptionLogs('recordJobFailure', recordIdsByError);
    }

    // Updates Leads in system mode with partial success while LeadTrigger is
    // bypassed, restoring the previous flag afterwards (also when the update throws).
    private static List<Database.SaveResult> updateLeadsSkippingAssignment(List<Lead> leads) {
        if (leads.isEmpty()) return new List<Database.SaveResult>();
        Boolean previousBypassTrigger = TriggerUtility.byPassTrigger;
        TriggerUtility.byPassTrigger = true;
        try {
            return Database.update(leads, false, AccessLevel.SYSTEM_MODE);
        } finally {
            TriggerUtility.byPassTrigger = previousBypassTrigger;
        }
    }

    // Saves transaction outcomes in system mode. A retry bump on a Draft
    // transaction makes IntegrationTransactionHandler schedule another job.
    private static void updateTransactions(List<Integration_Transaction__c> txns, String operation,
        Map<String, Set<String>> recordIdsByError) {
        if (txns.isEmpty()) return;
        groupSaveErrors(recordIdsByError, operation, txns, Database.update(txns, false, AccessLevel.SYSTEM_MODE));
    }

    // Groups failed saves by operation, status code and message, collecting
    // the record IDs for each group.
    private static void groupSaveErrors(Map<String, Set<String>> recordIdsByError, String operation,
        List<SObject> records, List<Database.SaveResult> saves) {
        for (Integer i = 0; i < saves.size(); i++) {
            for (Database.Error err : saves[i].getErrors()) {
                String key = operation + ': ' + err.getStatusCode() + ': ' + err.getMessage();
                if (!recordIdsByError.containsKey(key)) recordIdsByError.put(key, new Set<String>());
                recordIdsByError.get(key).add(String.valueOf(records[i].Id));
            }
        }
    }

    // Inserts one ExceptionHandler__c per grouped error. A failed log insert
    // goes to the debug log only, to avoid recursive logging.
    private static void insertExceptionLogs(String methodName, Map<String, Set<String>> recordIdsByError) {
        if (recordIdsByError.isEmpty()) return;
        List<ExceptionHandler__c> logs = new List<ExceptionHandler__c>();
        for (String error : recordIdsByError.keySet()) {
            String message = error;
            if (!recordIdsByError.get(error).isEmpty()) {
                message += ' | Record IDs: ' + String.join(new List<String>(recordIdsByError.get(error)), ',');
            }
            logs.add(new ExceptionHandler__c(
                Name = 'PincodeLookupQueueable',
                Class_Name__c = methodName,
                Error_Message__c = truncateToFieldLength(message, ExceptionHandler__c.Error_Message__c)
            ));
        }
        for (Database.SaveResult save : Database.insert(logs, false, AccessLevel.SYSTEM_MODE)) {
            for (Database.Error err : save.getErrors()) {
                System.debug(LoggingLevel.ERROR, 'Exception log insert failed: ' + err.getMessage());
            }
        }
    }

    private static void logException(String methodName, String message) {
        insertExceptionLogs(methodName, new Map<String, Set<String>>{ message => new Set<String>() });
    }

    private static String describe(Exception e) {
        return (e.getTypeName() + ': ' + e.getMessage() + ' | Line ' + e.getLineNumber()
            + ' | ' + e.getStackTraceString()).abbreviate(32000);
    }

    private static void assignToCentralDesk(Lead lead, String lookupStatus) {
        lead.Assignment_Evaluated__c = true;
        lead.Assignment_Date__c = System.now();
        lead.OwnerId = LeadAssignmentService.getCentralDeskQueueId();
        lead.Pincode_Lookup_Status__c = lookupStatus;
    }

    private static Integer nextRetryCount(Integration_Transaction__c txn) {
        return (txn.No_of_Retries__c == null ? 0 : txn.No_of_Retries__c.intValue()) + 1;
    }

    // Returns the trimmed pincode from the JSON request, or null when the
    // request is missing or unreadable.
    private static String readPincodeFromRequest(Integration_Transaction__c txn) {
        try {
            Map<String, Object> request = (Map<String, Object>) JSON.deserializeUntyped(txn.Request__c);
            String pincode = (String) request.get('pincode');
            return pincode == null ? null : pincode.trim();
        } catch (Exception e) {
            return null;
        }
    }

    private static LookupResult buildErrorResult(String message) {
        LookupResult lookup = new LookupResult();
        lookup.state = LookupState.ERROR;
        lookup.error = message;
        return lookup;
    }

    private static LookupResult notFoundResult() {
        LookupResult lookup = new LookupResult();
        lookup.state = LookupState.NOT_FOUND;
        return lookup;
    }

    // One standalone lookup: token request, then pincode request.
    @TestVisible
    private static LookupResult lookupPincode(String pincode) {
        TokenResult token = requestAccessToken();
        return token.error == null ? callPincodeEndpoint(pincode, token.token) : buildErrorResult(token.error);
    }

    // Requests an OAuth token; returns the access_token or an error.
    private static TokenResult requestAccessToken() {
        TokenResult result = new TokenResult();
        try {
            HttpRequest request = new HttpRequest();
            request.setEndpoint(TOKEN_ENDPOINT);
            request.setMethod('POST');
            request.setHeader('Content-Type', 'application/x-www-form-urlencoded');
            request.setTimeout(7000);
            request.setBody('grant_type=client_credentials&scope='
                + EncodingUtil.urlEncode('authtest/waybillapps', 'UTF-8'));
            HttpResponse response = new Http().send(request);
            if (response.getStatusCode() != 200) {
                result.error = 'Token endpoint HTTP ' + response.getStatusCode();
            } else {
                Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(response.getBody());
                result.token = body == null ? null : (String) body.get('access_token');
                if (String.isBlank(result.token)) result.error = 'Token response is missing access_token.';
            }
        } catch (Exception e) {
            result.error = 'Token request failed: ' + e.getTypeName() + ': ' + e.getMessage();
        }
        return result;
    }

    // Sends one pincode to PropelI. Exactly one row with areaName and
    // regionName is FOUND; empty data or zero/multiple rows are NOT_FOUND;
    // HTTP, response-shape and callout failures are ERROR.
    private static LookupResult callPincodeEndpoint(String pincode, String token) {
        LookupResult lookup = new LookupResult();
        HttpRequest request = new HttpRequest();
        request.setEndpoint(PINCODE_ENDPOINT);
        request.setMethod('POST');
        request.setHeader('Content-Type', 'application/json');
        request.setHeader('Authorization', token); // raw token, no "Bearer "
        request.setTimeout(7000);
        request.setBody(JSON.serialize(new Map<String, String>{ 'pincode' => pincode }));
        try {
            HttpResponse response = new Http().send(request);
            lookup.statusCode = response.getStatusCode();
            // Never store the token on the transaction.
            lookup.response = response.getBody() == null ? null : response.getBody().replace(token, '[REDACTED]');
            if (lookup.statusCode != 200) {
                lookup.state = LookupState.ERROR;
                lookup.error = 'HTTP ' + lookup.statusCode;
                return lookup;
            }
            Map<String, Object> payload = (Map<String, Object>) JSON.deserializeUntyped(lookup.response);
            if (payload == null || (String) payload.get('status') != 'SUCCESS') {
                lookup.state = LookupState.ERROR;
                lookup.error = 'Response status is not SUCCESS.';
                return lookup;
            }
            Map<String, Object> data = (Map<String, Object>) payload.get('data');
            if (data == null) throw new CalloutException('Missing data object.');
            // PropelI returns an empty data object when the pincode is not served.
            if (data.isEmpty()) {
                lookup.state = LookupState.NOT_FOUND;
                return lookup;
            }
            List<Object> rows = (List<Object>) data.get('responseData');
            if (rows == null) throw new CalloutException('Missing responseData array.');
            if (rows.size() != 1) {
                lookup.state = LookupState.NOT_FOUND;
                return lookup;
            }
            Map<String, Object> row = (Map<String, Object>) rows[0];
            lookup.area = (String) row.get('areaName');
            if (String.isBlank(lookup.area)) throw new CalloutException('Missing areaName.');
            lookup.region = (String) row.get('regionName');
            if (String.isBlank(lookup.region)) throw new CalloutException('Missing regionName.');
            lookup.area = lookup.area.trim();
            lookup.region = lookup.region.trim();
            lookup.state = LookupState.FOUND;
        } catch (Exception e) {
            lookup.state = LookupState.ERROR;
            lookup.error = e.getTypeName() + ': ' + e.getMessage().replace(token, '[REDACTED]');
        }
        return lookup;
    }

    // Truncates a value to the field's length; preserves null.
    private static String truncateToFieldLength(String value, Schema.SObjectField field) {
        Integer maxLength = field.getDescribe().getLength();
        return value == null || value.length() <= maxLength ? value : value.substring(0, maxLength);
    }

    // Runs after an uncatchable parent-job failure so the Draft transactions
    // are still recorded for retry or failure.
    public without sharing class PincodeLookupFinalizer implements Finalizer {
        private Set<Id> txnIds;

        public PincodeLookupFinalizer(Set<Id> txnIds) {
            this.txnIds = txnIds;
        }

        public void execute(FinalizerContext context) {
            if (context.getResult() != ParentJobResult.UNHANDLED_EXCEPTION) return;
            try {
                String message = PincodeLookupQueueable.describe(context.getException());
                PincodeLookupQueueable.logException('execute', message);
                PincodeLookupQueueable.recordJobFailure(txnIds, message);
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR, 'PincodeLookupFinalizer failed: ' + e.getMessage());
            }
        }
    }
}
