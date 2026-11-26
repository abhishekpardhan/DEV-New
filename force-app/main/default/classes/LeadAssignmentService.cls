/**
* @File Name          : LeadAssignmentService.cls
* @Description        : Resolves Lead pincodes and assigns eligible Leads to an Area Manager or Central Desk
* @Author             : Abhishek
* @Group              : GT
* @Last Modified By   : Abhishek
* @Last Modified On   : 25/11/2026
*==============================================================================
* Ver         Date              Author              Modification
*==============================================================================
* 1.0         28/10/2026        Abhishek            Class Created
* 1.1         25/11/2026        Abhishek            Renamed methods for clarity and removed duplicate code;
*                                                   Area Manager lookup cached per transaction so after insert
*                                                   does not query again; assignment errors now block the save
*                                                   (addError) instead of being only logged;
**/
public inherited sharing class LeadAssignmentService {
    private static Id centralDeskQueueId;
    // Active Area Manager IDs by normalized area, cached for the transaction so
    // the after-insert owner lookup reuses the before-insert query.
    private static Map<String, List<Id>> managersByArea = new Map<String, List<Id>>();

    /**
     * Flags Website and Case Leads for Central Desk, then resolves each flagged
     * Lead's pincode locally. A match fills Area__c and Region__c, completes the
     * lookup and sets the assignment fields; the owner is transferred after
     * commit by completeAssignmentAfterInsert. No match marks the Lead Pending.
     * Unflagged Leads are left unchanged.
     * @param newLeads Leads being inserted.
     */
    public static void prepareAssignmentOnInsert(List<Lead> newLeads) {
        try {
            List<Lead> flaggedLeads = new List<Lead>();
            for (Lead lead : newLeads) {
                if (lead.Assign_to_Central_Desk__c == true) flaggedLeads.add(lead);
            }
            // Only the assignment fields are set here. The owner is not changed until after insert,
            // because the Lead is not yet committed and the owner change is published as an event.
            List<Lead> matchedLeads = checkPincodeLocal(flaggedLeads, null);
            setAssignmentFields(matchedLeads, findOwnersByArea(matchedLeads));
        } catch (Exception e) {
            failLeads(newLeads, 'prepareAssignmentOnInsert', e);
        }
    }

    /**
     * Publishes the owner change for Leads assigned during insert and creates
     * Draft pincode lookup transactions for flagged Leads still Pending.
     * @param newLeads Leads that were inserted.
     */
    public static void completeAssignmentAfterInsert(List<Lead> newLeads) {
        try {
            List<Lead> assignedLeads = new List<Lead>();
            for (Lead lead : newLeads) {
                if (lead.Assignment_Evaluated__c == true &&
                    lead.Pincode_Lookup_Status__c == 'Completed') {
                    assignedLeads.add(lead);
                }
            }
            // Reuses the manager query cached in before insert; Trigger.new is only read here.
            publishOwnerChangeEvents(collectOwnerChanges(assignedLeads, findOwnersByArea(assignedLeads)));
            createPincodeLookupTransactions(newLeads);
        } catch (Exception e) {
            failLeads(newLeads, 'completeAssignmentAfterInsert', e);
        }
    }

    /**
     * Handles a false-to-true change of Assign_to_Central_Desk__c. A Lead that
     * was already evaluated goes straight to Central Desk. On a first request
     * the pincode is resolved locally, or a Draft lookup transaction is created
     * when there is no local match. Owner changes are published as events and
     * applied by trg_JourneyUpdateEvent after this save commits.
     * @param newLeads Updated Lead values.
     * @param oldMap Lead values before the update, keyed by Id.
     */
    public static void processCentralDeskRequest(List<Lead> newLeads, Map<Id, Lead> oldMap) {
        try {
            Map<Id, Id> ownerChanges = new Map<Id, Id>();
            List<Lead> firstRequests = new List<Lead>();
            for (Lead lead : newLeads) {
                Lead old = oldMap.get(lead.Id);
                if (old.Assign_to_Central_Desk__c == false && lead.Assign_to_Central_Desk__c == true) {
                    if (old.Assignment_Evaluated__c == true) {
                        // Re-request: record when it was sent to Central Desk again.
                        lead.Assignment_Date__c = System.now();
                        Id queueId = getCentralDeskQueueId();
                        if (lead.OwnerId != queueId) ownerChanges.put(lead.Id, queueId);
                    } else {
                        firstRequests.add(lead);
                    }
                }
            }
            List<Lead> pendingLeads = new List<Lead>();
            List<Lead> matchedLeads = checkPincodeLocal(firstRequests, pendingLeads);
            List<Id> owners = findOwnersByArea(matchedLeads);
            setAssignmentFields(matchedLeads, owners);
            ownerChanges.putAll(collectOwnerChanges(matchedLeads, owners));
            createPincodeLookupTransactions(pendingLeads);
            // Update_Event__e is PublishAfterCommit: events are discarded if this save fails.
            publishOwnerChangeEvents(ownerChanges);
        } catch (Exception e) {
            failLeads(newLeads, 'processCentralDeskRequest', e);
        }
    }

    /**
     * Assigns each Lead to the sole active Area Manager for its area, or to the
     * Central Desk queue when there is no unique match. Sets
     * Assignment_Date__c and Assignment_Evaluated__c in either case.
     * @param leads Leads to assign; null or empty input is left unchanged.
     */
    public static void assignOwnerByArea(List<Lead> leads) {
        if (leads == null || leads.isEmpty()) return;
        List<Id> owners = findOwnersByArea(leads);
        setAssignmentFields(leads, owners);
        for (Integer i = 0; i < leads.size(); i++) leads[i].OwnerId = owners[i];
    }

    // Returns the owner for each Lead, in list order: the sole active Area
    // Manager for its area, or the Central Desk queue when there is no unique
    // match. Does not change the Leads.
    private static List<Id> findOwnersByArea(List<Lead> leads) {
        List<Id> owners = new List<Id>();
        if (leads.isEmpty()) return owners;
        Set<String> areas = new Set<String>();
        for (Lead lead : leads) {
            if (String.isNotBlank(lead.Area__c)) areas.add(lead.Area__c.trim());
        }
        Map<String, List<Id>> managers = getCachedManagersByArea(areas);
        for (Lead lead : leads) {
            List<Id> matches = managers.get(normalizeArea(lead.Area__c));
            owners.add(matches != null && matches.size() == 1 ? matches[0] : getCentralDeskQueueId());
        }
        return owners;
    }

    // Sets the assignment result fields for each Lead; never changes OwnerId.
    // A queue owner keeps the Lead flagged for Central Desk; an Area Manager clears the flag.
    private static void setAssignmentFields(List<Lead> leads, List<Id> owners) {
        Datetime assignedAt = System.now();
        for (Integer i = 0; i < leads.size(); i++) {
            leads[i].Assign_to_Central_Desk__c = owners[i].getSobjectType() == Group.SObjectType;
            leads[i].Assignment_Date__c = assignedAt;
            leads[i].Assignment_Evaluated__c = true;
        }
    }

    // Returns the new owner for each saved Lead whose owner differs from its current owner.
    private static Map<Id, Id> collectOwnerChanges(List<Lead> leads, List<Id> owners) {
        Map<Id, Id> ownerChanges = new Map<Id, Id>();
        for (Integer i = 0; i < leads.size(); i++) {
            if (leads[i].Id != null && leads[i].OwnerId != owners[i]) ownerChanges.put(leads[i].Id, owners[i]);
        }
        return ownerChanges;
    }

    public static Id getCentralDeskQueueId() {
        if (centralDeskQueueId == null) centralDeskQueueId = new ReferenceData().getCentralDeskQueueId();
        return centralDeskQueueId;
    }

    // Resolves each Lead's pincode locally. A match fills Area__c and Region__c
    // and completes the lookup; no match marks the Lead Pending and adds it to
    // pendingLeads when that list is supplied. Returns the matched Leads.
    private static List<Lead> checkPincodeLocal(List<Lead> leads, List<Lead> pendingLeads) {
        Set<String> pincodes = new Set<String>();
        for (Lead lead : leads) {
            if (String.isNotBlank(lead.PostalCode)) pincodes.add(lead.PostalCode.trim());
        }
        Map<String, AreaRegion> areaByPincode = findAreaRegionByPincode(pincodes);
        List<Lead> matchedLeads = new List<Lead>();
        for (Lead lead : leads) {
            AreaRegion match = String.isBlank(lead.PostalCode) ? null : areaByPincode.get(lead.PostalCode.trim());
            if (match == null) {
                lead.Pincode_Lookup_Status__c = 'Pending';
                if (pendingLeads != null) pendingLeads.add(lead);
            } else {
                lead.Area__c = match.area;
                lead.Region__c = match.region;
                lead.Pincode_Lookup_Status__c = 'Completed';
                matchedLeads.add(lead);
            }
        }
        return matchedLeads;
    }

    private static void publishOwnerChangeEvents(Map<Id, Id> ownerChanges) {
        if (ownerChanges.isEmpty()) return;
        List<Update_Event__e> events = new List<Update_Event__e>();
        for (Id leadId : ownerChanges.keySet()) {
            events.add(new Update_Event__e(
                ObjectName__c = 'Lead',
                ObjectId__c = String.valueOf(leadId),
                FieldName__c = 'OwnerId',
                Field_Value__c = String.valueOf(ownerChanges.get(leadId))
            ));
        }
        for (Database.SaveResult result : EventBus.publishWithAccessLevel(events, AccessLevel.SYSTEM_MODE)) {
            if (!result.isSuccess()) {
                throw new ConfigurationException('Lead ownership event could not be published: '
                    + result.getErrors()[0].getMessage());
            }
        }
    }

    // Creates a Draft lookup transaction for each flagged, Pending Lead with a
    // postal code. Rows are inserted independently; failures are logged grouped
    // by error message with their Lead IDs.
    private static void createPincodeLookupTransactions(List<Lead> leads) {
        List<Integration_Transaction__c> txns = new List<Integration_Transaction__c>();
        for (Lead lead : leads) {
            if (lead.Assign_to_Central_Desk__c == true &&
                lead.Pincode_Lookup_Status__c == 'Pending' &&
                String.isNotBlank(lead.PostalCode)) {
                txns.add(new Integration_Transaction__c(
                    Object_Name__c     = 'Lead',
                    Record_Id__c       = String.valueOf(lead.Id),
                    Operation_Type__c  = System.Label.OperationType_PropelI_PincodeLookup,
                    Status__c          = 'Draft',
                    No_of_Retries__c   = 0,
                    MSAPushEndpoint__c = 'callout:Propeli_Pincode_API',
                    Request__c         = JSON.serialize(new Map<String, String>{ 'pincode' => lead.PostalCode.trim() })
                ));
            }
        }
        if (txns.isEmpty()) return;

        Map<String, List<String>> leadIdsByError = new Map<String, List<String>>();
        List<Database.SaveResult> results = Database.insert(txns, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            for (Database.Error err : results[i].getErrors()) {
                if (!leadIdsByError.containsKey(err.getMessage())) {
                    leadIdsByError.put(err.getMessage(), new List<String>());
                }
                leadIdsByError.get(err.getMessage()).add(txns[i].Record_Id__c);
            }
        }
        List<ExceptionHandler__c> logs = new List<ExceptionHandler__c>();
        for (String message : leadIdsByError.keySet()) {
            logs.add(new ExceptionHandler__c(
                Name = 'createPincodeLookupTransactions',
                Class_Name__c = 'LeadAssignmentService',
                Error_Message__c = message + ':-' + String.join(leadIdsByError.get(message), ',')
            ));
        }
        if (!logs.isEmpty()) ExceptionHandling.Exceptions(logs);
    }

    // Logs the exception and blocks the save, so a Lead is never saved
    // half-assigned without the user seeing an error.
    private static void failLeads(List<Lead> leads, String methodName, Exception e) {
        logException(methodName, e);
        for (Lead lead : leads) lead.addError('Lead assignment failed: ' + e.getMessage());
    }

    private static void logException(String methodName, Exception e) {
        try {
            String message = e.getTypeName() + ': ' + e.getMessage()
                + ' | Line ' + e.getLineNumber() + ' | ' + e.getStackTraceString();
            ExceptionHandling.Exception('LeadAssignmentService', methodName, message.abbreviate(32000));
        } catch (Exception logEx) {
            System.debug(LoggingLevel.ERROR, 'ExceptionHandling failed: ' + logEx.getMessage());
        }
    }

    // Returns managers for the requested areas, querying only areas not
    // already cached in this transaction. Areas without managers cache as empty.
    private static Map<String, List<Id>> getCachedManagersByArea(Set<String> areas) {
        Set<String> uncachedAreas = new Set<String>();
        for (String area : areas) {
            if (!managersByArea.containsKey(normalizeArea(area))) uncachedAreas.add(area);
        }
        if (!uncachedAreas.isEmpty()) {
            Map<String, List<Id>> found = new ReferenceData().getManagersByArea(uncachedAreas);
            for (String area : uncachedAreas) {
                String key = normalizeArea(area);
                managersByArea.put(key, found.containsKey(key) ? found.get(key) : new List<Id>());
            }
        }
        return managersByArea;
    }

    @TestVisible
    private static String normalizeArea(String value) {
        return String.isBlank(value) ? null : value.trim().toUpperCase();
    }

    @TestVisible
    private static Map<String, AreaRegion> findAreaRegionByPincode(Set<String> pincodes) {
        Set<String> trimmed = new Set<String>();
        if (pincodes != null) {
            for (String pincode : pincodes) {
                if (String.isNotBlank(pincode)) trimmed.add(pincode.trim());
            }
        }
        return new ReferenceData().getAreaRegionByPincode(trimmed);
    }

    public class ConfigurationException extends Exception {}

    public class AreaRegion {
        public String area;
        public String region;
        public AreaRegion(String area, String region) {
            this.area = area;
            this.region = region;
        }
    }

    // Reads queue, manager, pincode and branch reference data independently of
    // Lead record sharing.
    private without sharing class ReferenceData {

        // Active Area Manager IDs grouped by normalized area. All matches are
        // kept so the caller can detect multiple managers.
        public Map<String, List<Id>> getManagersByArea(Set<String> areas) {
            Map<String, List<Id>> result = new Map<String, List<Id>>();
            if (areas.isEmpty()) return result;
            for (User manager : [
                SELECT Id, Area__c FROM User
                WHERE IsActive = true
                  AND Designation__c = 'Area Manager'
                  AND Area__c IN :areas
                WITH SYSTEM_MODE
            ]) {
                String key = LeadAssignmentService.normalizeArea(manager.Area__c);
                if (key == null) continue;
                if (!result.containsKey(key)) result.put(key, new List<Id>());
                result.get(key).add(manager.Id);
            }
            return result;
        }

        // Resolves pincodes through Pincode__c and PropelI Branch_Master__c,
        // using the oldest record for duplicates. Only branches with a nonblank
        // area are returned.
        public Map<String, AreaRegion> getAreaRegionByPincode(Set<String> pincodes) {
            Map<String, AreaRegion> result = new Map<String, AreaRegion>();
            if (pincodes.isEmpty()) return result;

            Map<String, String> branchByPincode = new Map<String, String>();
            Set<String> branchCodes = new Set<String>();
            for (Pincode__c pincode : [
                SELECT Pincode__c, Branch_Cd__c
                FROM Pincode__c
                WHERE Pincode__c IN :pincodes
                WITH SYSTEM_MODE
                ORDER BY CreatedDate ASC
            ]) {
                if (!branchByPincode.containsKey(pincode.Pincode__c)) {
                    branchByPincode.put(pincode.Pincode__c, pincode.Branch_Cd__c);
                    if (String.isNotBlank(pincode.Branch_Cd__c)) branchCodes.add(pincode.Branch_Cd__c);
                }
            }
            if (branchCodes.isEmpty()) return result;

            Map<String, AreaRegion> areaByBranch = new Map<String, AreaRegion>();
            for (Branch_Master__c branch : [
                SELECT Branch_Code__c, Area__c, Region__c
                FROM Branch_Master__c
                WHERE Branch_Code__c IN :branchCodes
                  AND is_PropelI_Branch__c = true
                WITH SYSTEM_MODE
                ORDER BY Branch_Code__c, CreatedDate ASC
            ]) {
                if (!areaByBranch.containsKey(branch.Branch_Code__c)) {
                    areaByBranch.put(branch.Branch_Code__c, new AreaRegion(branch.Area__c, branch.Region__c));
                }
            }
            for (String pincode : branchByPincode.keySet()) {
                AreaRegion match = areaByBranch.get(branchByPincode.get(pincode));
                if (match != null && String.isNotBlank(match.area)) result.put(pincode, match);
            }
            return result;
        }

        // The Central_Desk queue is the fallback owner; a missing queue is a
        // configuration error.
        public Id getCentralDeskQueueId() {
            List<Group> queues = [
                SELECT Id FROM Group
                WHERE Type = 'Queue' AND DeveloperName = 'Central_Desk'
                LIMIT 1
            ];
            if (queues.isEmpty()) {
                throw new ConfigurationException(
                    'Required Lead queue Central_Desk is missing. Configure the Central Desk queue.');
            }
            return queues[0].Id;
        }
    }
}
