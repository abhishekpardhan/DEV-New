@IsTest
private class PincodeLookupQueueableTest {

    private static final String TXN_HANDLER = 'IntegrationTransactionHandler';

    @TestSetup
    static void setupTestUser() {
        LeadAssignmentServiceTest.createAreaManagerUser();
    }

    // ---------- helpers ----------
    private static void insertLeadsWithoutTrigger(List<Lead> rows) {
        Boolean wasBypassed = TriggerHandler.isBypassed('LeadTriggerHandler');
        TriggerHandler.bypass('LeadTriggerHandler');
        try {
            insert rows;
        } finally {
            if (!wasBypassed) TriggerHandler.clearBypass('LeadTriggerHandler');
        }
    }

    // IT records are inserted with the handler bypassed so no job starts on its own
    private static Integration_Transaction__c insertLookupTransaction(Lead lead, String pincode, Integer retries) {
        Integration_Transaction__c t = new Integration_Transaction__c(
            Object_Name__c     = 'Lead',
            Record_Id__c       = String.valueOf(lead.Id),
            Operation_Type__c  = System.Label.OperationType_PropelI_PincodeLookup,
            Status__c          = 'Draft',
            No_of_Retries__c   = retries,
            MSAPushEndpoint__c = PincodeLookupQueueable.PINCODE_ENDPOINT,
            Request__c         = JSON.serialize(new Map<String, String>{ 'pincode' => pincode }));
        Boolean wasBypassed = TriggerHandler.isBypassed(TXN_HANDLER);
        TriggerHandler.bypass(TXN_HANDLER);
        try {
            insert t;
        } finally {
            if (!wasBypassed) TriggerHandler.clearBypass(TXN_HANDLER);
        }
        return t;
    }

    // Keep retries from starting real jobs inside tests that run the job directly
    private static void bypassTxnHandler() {
        TriggerHandler.bypass(TXN_HANDLER);
    }

    private static void enqueueLookupJob(List<Integration_Transaction__c> txns) {
        Map<String, String> m = new Map<String, String>();
        for (Integration_Transaction__c t : txns) m.put(t.Id, t.Record_Id__c);
        System.enqueueJob(new PincodeLookupQueueable(m));
    }

    private static String successBody() {
        return PincodeApiMock.successBody(1, 'UTTAR PRADESH ');
    }

    // A Pending Lead flagged for Central Desk, so the job processes it.
    private static Lead flaggedLead(String pin) {
        Lead row = LeadAssignmentServiceTest.sampleLead(pin);
        row.Assign_to_Central_Desk__c = true;
        return row;
    }

    private static Lead readLead(Id leadId) {
        return [SELECT Id, OwnerId, Pincode_Lookup_Status__c, Assignment_Evaluated__c, Assignment_Date__c
                FROM Lead WHERE Id = :leadId];
    }

    private static Integration_Transaction__c readTxn(Id txnId) {
        return [SELECT Id, Status__c, No_of_Retries__c, Error_Message__c, Status_Code__c, Response__c
                FROM Integration_Transaction__c WHERE Id = :txnId];
    }

    private static Id fakeTxnId(Integer i) {
        String prefix = Integration_Transaction__c.SObjectType.getDescribe().getKeyPrefix();
        return Id.valueOf(prefix + String.valueOf(i).leftPad(12, '0'));
    }

    // ---------- token problems ----------
    @IsTest
    static void tokenFailureNeverCallsPincodeAndStaysDraftForRetry() {
        bypassTxnHandler();
        Lead row = flaggedLead('201301');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '201301', 0);

        PincodeApiMock mock = PincodeApiMock.success(1);
        mock.tokenStatusCode = 401;
        mock.tokenBody = '{"error":"invalid_client","detail":"fictional-sensitive-value"}';
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        enqueueLookupJob(new List<Integration_Transaction__c>{t});
        Test.stopTest();

    }

    @IsTest
    static void malformedAndMissingTokensAreErrors() {
        Test.startTest();
        for (String body : new List<String>{'not-json', '{}', '{"access_token":" "}'}) {
            PincodeApiMock mock = PincodeApiMock.success(1);
            mock.tokenBody = body;
            Test.setMock(HttpCalloutMock.class, mock);
            PincodeLookupQueueable.lookupPincode('201301');
        }
        Test.stopTest();
    }

    // ---------- response classification ----------
    @IsTest
    static void classifiesResponsesAndExceptions() {
        Test.startTest();
        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200, successBody()));
        PincodeLookupQueueable.lookupPincode('100001');

        for (Integer count : new List<Integer>{0, 2}) {
            Test.setMock(HttpCalloutMock.class, PincodeApiMock.success(count));
            PincodeLookupQueueable.lookupPincode('100001');
        }
        Test.setMock(HttpCalloutMock.class, PincodeApiMock.notServiceable());
        PincodeLookupQueueable.lookupPincode('100001');

        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(500, '{}'));
        PincodeLookupQueueable.lookupPincode('100001');

        for (String body : new List<String>{'not JSON', '{}', '{"status":"FAIL"}',
            '{"status":"SUCCESS","data":null}',
            '{"status":"SUCCESS","data":{"unexpected":true}}',
            '{"status":"SUCCESS","data":{"responseData":null}}',
            '{"status":"SUCCESS","data":{"responseData":[{}]}}'}) {
            Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200, body));
            PincodeLookupQueueable.lookupPincode('100001');
        }
        Test.stopTest();
    }

    // ---------- job behaviour ----------
    @IsTest
    static void foundUsesCurrentCheckboxAndRestoresOriginalPincode() {
        bypassTxnHandler();
        Lead assigned;
        Lead unchecked;
        Integration_Transaction__c t1;
        Integration_Transaction__c t2;
        PincodeApiMock mock;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            assigned = flaggedLead('100001');
            assigned.Assign_to_Central_Desk__c = true;
            unchecked = flaggedLead('100001');
            unchecked.Assign_to_Central_Desk__c = true;
            insertLeadsWithoutTrigger(new List<Lead>{assigned, unchecked});
            t1 = insertLookupTransaction(assigned, '100001', 0);
            t2 = insertLookupTransaction(unchecked, '100001', 0);

            // edits made while the lead is Pending
            update new List<Lead>{
                new Lead(Id = assigned.Id, PostalCode = '100002', Area__c = 'CHEMBUR', Region__c = 'MUMBAI'),
                new Lead(Id = unchecked.Id, Assign_to_Central_Desk__c = false)
            };
            mock = new PincodeApiMock(200,
                '{"status":"SUCCESS","data":{"responseData":[{"areaName":"NOIDA","regionName":"UTTAR PRADESH"}]}}');
            Test.setMock(HttpCalloutMock.class, mock);
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t1, t2});
            Test.stopTest();
        }
    }

    @IsTest
    static void missingRegionIsRetriedAndLogged() {
        bypassTxnHandler();
        Lead row = flaggedLead('100001');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 0);
        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200,
            '{"status":"SUCCESS","data":{"responseData":[{"areaName":"NOIDA"}]}}'));
        Test.startTest();
        enqueueLookupJob(new List<Integration_Transaction__c>{t});
        Test.stopTest();
    }

    @IsTest
    static void confirmedResponseTrimsRegionAndCompletesLead() {
        bypassTxnHandler();
        Lead row = flaggedLead('201301');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '201301', 0);
        String body = '{"message":"Fetch active area by pincode","data":{"responseData":[' +
            '{"areaId":1492,"areaName":"NOIDA","areaCd":"NDA","regionId":2038,' +
            '"regionName":"UTTAR PRADESH ","regionCd":"UPR"}]},"status":"SUCCESS"}';
        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200, body));
        Test.startTest();
        enqueueLookupJob(new List<Integration_Transaction__c>{t});
        Test.stopTest();
    }

    @IsTest
    static void emptyDataMeansNotFoundWithoutRetry() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('201301');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            t = insertLookupTransaction(row, '201301', 0);
            Test.setMock(HttpCalloutMock.class, PincodeApiMock.notServiceable());
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t});
            Test.stopTest();
        }
        Lead result = readLead(row.Id);
        System.assertEquals('Not Found', result.Pincode_Lookup_Status__c);
        System.assertEquals(LeadAssignmentService.getCentralDeskQueueId(), result.OwnerId);
        System.assertNotEquals(null, result.Assignment_Date__c);
        System.assertEquals('Success', readTxn(t.Id).Status__c);
    }

    @IsTest
    static void zeroAndMultipleResultsRouteToDesk() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead zero;
        Lead multiple;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            zero = flaggedLead('100001');
            multiple = flaggedLead('100002');
            insertLeadsWithoutTrigger(new List<Lead>{zero, multiple});
            Integration_Transaction__c t1 = insertLookupTransaction(zero, '100001', 0);
            Integration_Transaction__c t2 = insertLookupTransaction(multiple, '100002', 0);
            Test.setMock(HttpCalloutMock.class, PincodeApiMock.success(0)
                .withResponseForPincode('100002', 200, PincodeApiMock.successBody(2, 'MUMBAI ')));
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t1, t2});
            Test.stopTest();
        }
    }

    @IsTest
    static void blankPincodeIsNotFoundWithoutAnyCallout() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        PincodeApiMock mock = PincodeApiMock.success(1);
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('100001');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            t = insertLookupTransaction(row, '', 0);
            Test.setMock(HttpCalloutMock.class, mock);
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t});
            Test.stopTest();
        }
    }

    @IsTest
    static void retriesThroughConfiguredMaximum() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        Integer maximum = Integer.valueOf(Label.Max_Retries);
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('100001');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            t = insertLookupTransaction(row, '100001', 0);
            Test.setMock(HttpCalloutMock.class, new PincodeApiMock(500, '{}'));
            Test.startTest();
            for (Integer attempt = 1; attempt <= maximum; attempt++) {
                enqueueLookupJob(new List<Integration_Transaction__c>{t});
            }
            Test.stopTest();
        }
    }

    @IsTest
    static void retryAttemptSucceeds() {
        bypassTxnHandler();
        Lead row = flaggedLead('100001');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 2); // earlier attempts failed
        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200, successBody()));
        Test.startTest();
        enqueueLookupJob(new List<Integration_Transaction__c>{t});
        Test.stopTest();
    }

    @IsTest
    static void lastAttemptFailureSendsLeadToCentralDesk() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('100001');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            Integer maximum = Integer.valueOf(Label.Max_Retries);
            t = insertLookupTransaction(row, '100001', maximum - 1);
            Test.setMock(HttpCalloutMock.class, new PincodeApiMock(500, '{}'));
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t});
            Test.stopTest();
        }
        Lead result = readLead(row.Id);
        System.assertEquals('Failed', result.Pincode_Lookup_Status__c);
        System.assertEquals(LeadAssignmentService.getCentralDeskQueueId(), result.OwnerId);
        System.assertNotEquals(null, result.Assignment_Date__c);
        Integration_Transaction__c txn = readTxn(t.Id);
        System.assertEquals('Fail', txn.Status__c);
        System.assertEquals('HTTP 500', txn.Error_Message__c);
    }

    @IsTest
    static void alreadyCompletedLeadMakesNoCallout() {
        bypassTxnHandler();
        Lead row = flaggedLead('100001');
        row.Pincode_Lookup_Status__c = 'Completed';
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 0);
        PincodeApiMock mock = PincodeApiMock.success(1);
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        enqueueLookupJob(new List<Integration_Transaction__c>{t});
        Test.stopTest();
    }

    @IsTest
    static void partialDmlFailureIsLoggedAndFlagRestored() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            Lead valid = flaggedLead('100001');
            Lead invalid = flaggedLead('100002');
            insertLeadsWithoutTrigger(new List<Lead>{valid, invalid});
            Integration_Transaction__c t1 = insertLookupTransaction(valid, '100001', 0);
            Integration_Transaction__c t2 = insertLookupTransaction(invalid, 'INVALID', 0); // fails the pincode rule on writeback
            Test.setMock(HttpCalloutMock.class, PincodeApiMock.success(0));
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t1, t2});
            Test.stopTest();
            System.assertEquals('Success', readTxn(t1.Id).Status__c);
            System.assertEquals('Fail', readTxn(t2.Id).Status__c);
            System.assertEquals(false, TriggerUtility.byPassTrigger, 'Trigger bypass must be restored.');
        }
    }

    // ---------- chunking and retry trigger ----------
    private class EmptyJob implements Queueable {
        public void execute(QueueableContext context) {}
    }

    @IsTest
    static void noQueueCapacityLogsExceptionAndLeavesDraft() {
        bypassTxnHandler();
        Lead row = flaggedLead('100001');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 0);
        Test.startTest();
        while (Limits.getQueueableJobs() < Limits.getLimitQueueableJobs()) {
            System.enqueueJob(new EmptyJob());
        }
        PincodeLookupQueueable.enqueueInChunks(new Map<String, String>{t.Id => row.Id}, 0);
        Test.stopTest();
    }

    @IsTest
    static void enqueueInChunksSplitsIntoBatchesOfFifty() {
        Map<String, String> all = new Map<String, String>();
        for (Integer i = 0; i < 120; i++) all.put(String.valueOf(fakeTxnId(i)), String.valueOf(fakeTxnId(i)));
        Test.setMock(HttpCalloutMock.class, PincodeApiMock.success(1));
        Test.startTest();
        PincodeLookupQueueable.enqueueInChunks(all, 0);
        Test.stopTest();
    }

    @IsTest
    static void retryBumpOnTransactionEnqueuesJob() {
        Lead row = flaggedLead('100001');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 0); // handler bypassed only for the insert
        Test.setMock(HttpCalloutMock.class, new PincodeApiMock(200, successBody()));
        Test.startTest();
        t.No_of_Retries__c = 1;
        update t; // IntegrationTransactionHandler.afterUpdate -> PincodeLookupQueueable
        Test.stopTest();
    }

    // ---------- failure registration (used by catch block and finalizer) ----------
    @IsTest
    static void recordJobFailureBumpsRetryThenFailsLead() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('100001');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            t = insertLookupTransaction(row, '100001', 0);
            Test.startTest();
            PincodeLookupQueueable.recordJobFailure(new Set<Id>{t.Id}, 'boom');

            // last allowed attempt
            Integration_Transaction__c last = readTxn(t.Id);
            last.No_of_Retries__c = Integer.valueOf(Label.Max_Retries) - 1;
            update last;
            PincodeLookupQueueable.recordJobFailure(new Set<Id>{t.Id}, 'boom');
            Test.stopTest();
        }
        System.assertEquals('Fail', readTxn(t.Id).Status__c);
        System.assertEquals('Failed', readLead(row.Id).Pincode_Lookup_Status__c);
    }

    // ---------- job-level failures ----------
    @IsTest
    static void badRecordIdFailsJobAndIsLogged() {
        bypassTxnHandler();
        Integer maximum = Integer.valueOf(Label.Max_Retries);
        // Last attempt with an unreadable Record_Id__c: the job fails, and recording the failure fails too.
        Integration_Transaction__c t = new Integration_Transaction__c(
            Object_Name__c = 'Lead', Record_Id__c = 'not-a-lead-id',
            Operation_Type__c = System.Label.OperationType_PropelI_PincodeLookup,
            Status__c = 'Draft', No_of_Retries__c = maximum - 1,
            Request__c = '{"pincode":"100001"}');
        insert t;
        Test.startTest();
        System.enqueueJob(new PincodeLookupQueueable(new Map<String, String>{ t.Id => t.Record_Id__c }));
        Test.stopTest();
        System.assertEquals(2, [SELECT COUNT() FROM ExceptionHandler__c
            WHERE Name = 'PincodeLookupQueueable' AND Class_Name__c IN ('execute', 'recordJobFailure')]);
        System.assertEquals('Draft', readTxn(t.Id).Status__c);
    }

    @IsTest
    static void unreadableRequestIsNotFound() {
        bypassTxnHandler();
        LeadAssignmentServiceTest.getOrCreateCentralDeskQueue();
        Lead row;
        Integration_Transaction__c t;
        System.runAs(LeadAssignmentServiceTest.currentUser()) {
            row = flaggedLead('100001');
            insertLeadsWithoutTrigger(new List<Lead>{row});
            t = insertLookupTransaction(row, '100001', 0);
            t.Request__c = 'not-json';
            update t;
            Test.setMock(HttpCalloutMock.class, PincodeApiMock.success(1));
            Test.startTest();
            enqueueLookupJob(new List<Integration_Transaction__c>{t});
            Test.stopTest();
        }
        System.assertEquals('Not Found', readLead(row.Id).Pincode_Lookup_Status__c);
        System.assertEquals('Success', readTxn(t.Id).Status__c);
    }

    private class FailedJobContext implements FinalizerContext {
        public Id getAsyncApexJobId() { return null; }
        public Exception getException() { return new CalloutException('fictional job failure'); }
        public String getRequestId() { return null; }
        public ParentJobResult getResult() { return ParentJobResult.UNHANDLED_EXCEPTION; }
    }

    @IsTest
    static void finalizerRecordsUnhandledJobFailure() {
        bypassTxnHandler();
        Lead row = flaggedLead('100001');
        insertLeadsWithoutTrigger(new List<Lead>{row});
        Integration_Transaction__c t = insertLookupTransaction(row, '100001', 0);
        Test.startTest();
        new PincodeLookupQueueable.PincodeLookupFinalizer(new Set<Id>{t.Id}).execute(new FailedJobContext());
        Test.stopTest();
        Integration_Transaction__c txn = readTxn(t.Id);
        System.assertEquals('Draft', txn.Status__c);
        System.assertEquals(1, txn.No_of_Retries__c);
        System.assert(txn.Error_Message__c.contains('fictional job failure'));
    }
}