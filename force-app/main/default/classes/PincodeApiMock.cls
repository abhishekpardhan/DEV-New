@IsTest
public class PincodeApiMock implements HttpCalloutMock {
    private static final String TEST_TOKEN = 'fictional-test-token';

    private Integer defaultStatusCode;
    private String defaultResponseBody;
    // Per-pincode responses; these take priority over the default response.
    private Map<String, Integer> statusCodeByPincode = new Map<String, Integer>();
    private Map<String, String> responseBodyByPincode = new Map<String, String>();

    public Integer calls = 0; // pincode endpoint calls only
    public Integer tokenCalls = 0;
    public Integer tokenStatusCode = 200;
    public String tokenBody = '{"access_token":"' + TEST_TOKEN + '","expires_in":3600}';

    // Request problems found by the mock. Call assertClean() to fail on them.
    public List<String> violations = new List<String>();

    public PincodeApiMock(Integer statusCode, String body) {
        this.defaultStatusCode = statusCode;
        this.defaultResponseBody = body;
    }

    // ---------- Ready-made responses (confirmed API shapes) ----------

    // One or more areas. Region has a trailing space on purpose, like the real API.
    public static PincodeApiMock success(Integer numberOfAreas) {
        return new PincodeApiMock(200, successBody(numberOfAreas, 'MUMBAI '));
    }

    // Pincode not serviceable: SUCCESS with data = {}
    public static PincodeApiMock notServiceable() {
        return new PincodeApiMock(200, notServiceableBody());
    }

    public static String successBody(Integer numberOfAreas, String regionName) {
        List<Object> rows = new List<Object>();
        for (Integer i = 0; i < numberOfAreas; i++) {
            Map<String, Object> row = new Map<String, Object>{
                'areaId' => i, 'areaCd' => 'SAMPLE_' + i, 'areaName' => 'BHIWANDI',
                'regionId' => 1, 'regionCd' => 'MUM'};
            if (regionName != null) row.put('regionName', regionName);
            rows.add(row);
        }
        return JSON.serialize(new Map<String, Object>{
            'message' => 'Fetch active area by pincode',
            'status'  => 'SUCCESS',
            'data'    => new Map<String, Object>{'responseData' => rows}});
    }

    public static String notServiceableBody() {
        return '{"message":"Fetch active area by pincode","data":{},"status":"SUCCESS"}';
    }

    // Different answer for a specific pincode, e.g. for mixed batches.
    public PincodeApiMock withResponseForPincode(String pincode, Integer statusCode, String body) {
        statusCodeByPincode.put(pincode, statusCode);
        responseBodyByPincode.put(pincode, body);
        return this;
    }

    public void assertClean() {
        System.assertEquals(0, violations.size(),
            'Mock found unexpected request details: ' + String.join(violations, ' | '));
    }

    // ---------- HttpCalloutMock ----------
    public HttpResponse respond(HttpRequest request) {
        recordViolation('POST'.equals(request.getMethod()), 'Method must be POST');

        if (request.getEndpoint() == PincodeLookupQueueable.TOKEN_ENDPOINT) {
            recordViolation('application/x-www-form-urlencoded'.equals(request.getHeader('Content-Type')),
                'Token request Content-Type');
            recordViolation('grant_type=client_credentials&scope=authtest%2Fwaybillapps'.equals(request.getBody()),
                'Token request body');
            tokenCalls++;
            HttpResponse tokenResponse = new HttpResponse();
            tokenResponse.setStatusCode(tokenStatusCode);
            tokenResponse.setBody(tokenBody);
            return tokenResponse;
        }

        recordViolation(PincodeLookupQueueable.PINCODE_ENDPOINT.equals(request.getEndpoint()),
            'Unexpected endpoint: ' + request.getEndpoint());
        recordViolation('application/json'.equals(request.getHeader('Content-Type')), 'API Content-Type');
        recordViolation(TEST_TOKEN.equals(request.getHeader('Authorization')),
            'Authorization must be the raw token, no Bearer prefix');

        String pincode;
        try {
            Map<String, Object> payload = (Map<String, Object>) JSON.deserializeUntyped(request.getBody());
            recordViolation(payload.size() == 1, 'Body must contain only pincode');
            pincode = (String) payload.get('pincode');
            recordViolation(pincode != null, 'pincode must be a String');
        } catch (Exception e) {
            violations.add('Bad request body: ' + e.getMessage());
        }
        calls++;

        Boolean hasPincodeResponse = pincode != null && statusCodeByPincode.containsKey(pincode);
        HttpResponse response = new HttpResponse();
        response.setStatusCode(hasPincodeResponse ? statusCodeByPincode.get(pincode) : defaultStatusCode);
        response.setHeader('Content-Type', 'application/json');
        response.setBody(hasPincodeResponse ? responseBodyByPincode.get(pincode) : defaultResponseBody);
        return response;
    }

    private void recordViolation(Boolean condition, String message) {
        if (!condition) violations.add(message);
    }
}
