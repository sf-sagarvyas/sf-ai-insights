/**
 * GenerateReportJobTest
 * Tests GenerateReportJob using virtual subclass pattern (Rule 2).
 * Http.send() is NEVER called — makeHttpCall() is overridden in all stubs.
 * Author: Sagar Vyas | sf-sagarvyas
 */
@IsTest
private class GenerateReportJobTest {

    // ── Base stub ─────────────────────────────────────────────────────────────

    private virtual class StubJob extends GenerateReportJob {
        private Id storedId;
        @TestVisible protected Integer callCount = 0;

        public StubJob(Id rid) {
            super(rid, 'test request', 'Test Report', 'u@example.com', 'Tester', 'THIS_FISCAL_YEAR', 'MINE');
            this.storedId = rid;
        }

        public Id getReportId() { return storedId; }

        protected virtual override String buildSchemaContext() {
            return 'Opportunity: Id, Name, StageName, Amount\nAccount: Id, Name\n';
        }

        protected virtual override String makeHttpCall(String b) {
            callCount++;
            if (callCount == 1) return buildOkResponse(
                'SELECT Name, StageName FROM Opportunity WITH SECURITY_ENFORCED LIMIT 5');
            if (callCount == 2) return buildOkResponse(minHtml());
            return buildOkResponse('<tr><td>Row</td></tr>');
        }
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    private static String buildOkResponse(String text) {
        return JSON.serialize(new Map<String, Object>{
            'content' => new List<Object>{
                new Map<String, Object>{ 'type' => 'text', 'text' => text }
            },
            'stop_reason' => 'end_turn',
            'usage' => new Map<String, Object>{ 'input_tokens' => 10, 'output_tokens' => 20 }
        });
    }

    private static String minHtml() {
        return '<!DOCTYPE html><html><body><h1>R</h1><p>S</p><tbody id="reportTableBody"></tbody><footer>C</footer></body></html>';
    }

    private static AI_Report__c run(StubJob j) {
        Id rid = j.getReportId();
        Test.startTest();
        j.execute(null);
        Test.stopTest();
        return [SELECT Status__c, Generated_SOQL__c, Record_Count__c, Sent_At__c, Error_Detail__c
                FROM AI_Report__c WHERE Id = :rid];
    }

    private static AI_Report__c makeReport() {
        AI_Report__c r = new AI_Report__c(
            Request_Text__c = 'test', Report_Title__c = 'Test', Status__c = 'Queued',
            Date_Range_Filter__c = 'THIS_FISCAL_YEAR', Owner_Filter__c = 'MINE'
        );
        insert r;
        return r;
    }

    // ── Happy path ────────────────────────────────────────────────────────────

    @IsTest
    static void testHappyPath() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob(r.Id));
        System.assertEquals('Sent', result.Status__c);
        System.assertNotEquals(null, result.Generated_SOQL__c);
    }

    // ── API error branch ──────────────────────────────────────────────────────

    private class StubJob_ApiError extends StubJob {
        public StubJob_ApiError(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            throw new GenerateReportJob.ClaudeApiException('API down');
        }
    }

    @IsTest
    static void testApiError() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_ApiError(r.Id));
        System.assertEquals('Failed', result.Status__c);
        System.assert(result.Error_Detail__c.contains('AI service error'));
    }

    // ── Bad SOQL branch ───────────────────────────────────────────────────────

    private class StubJob_BadSoql extends StubJob {
        public StubJob_BadSoql(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            callCount++;
            // Return bad SOQL every time so healing always fails
            return buildOkResponse('SELECT NONEXISTENT_FIELD_ZZZ FROM Opportunity WITH SECURITY_ENFORCED LIMIT 5');
        }
    }

    @IsTest
    static void testBadSoql() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_BadSoql(r.Id));
        System.assertEquals('Failed', result.Status__c);
    }

    // ── Empty content array ───────────────────────────────────────────────────

    private class StubJob_EmptyContent extends StubJob {
        public StubJob_EmptyContent(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            return JSON.serialize(new Map<String, Object>{
                'content' => new List<Object>(), 'stop_reason' => 'end_turn',
                'usage' => new Map<String, Object>{ 'input_tokens' => 0, 'output_tokens' => 0 }
            });
        }
    }

    @IsTest
    static void testEmptyContent() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_EmptyContent(r.Id));
        System.assertEquals('Failed', result.Status__c);
    }

    // ── Bad JSON ──────────────────────────────────────────────────────────────

    private class StubJob_BadJson extends StubJob {
        public StubJob_BadJson(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) { return 'NOT_VALID_JSON'; }
    }

    @IsTest
    static void testBadJson() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_BadJson(r.Id));
        System.assertEquals('Failed', result.Status__c);
    }

    // ── cleanSoql: missing SECURITY_ENFORCED before ORDER BY ─────────────────

    private class StubJob_MissingSecOrderBy extends StubJob {
        public StubJob_MissingSecOrderBy(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            callCount++;
            if (callCount == 1) return buildOkResponse('SELECT Name FROM Opportunity ORDER BY Name LIMIT 5');
            if (callCount == 2) return buildOkResponse(minHtml());
            return buildOkResponse('<tr><td>Row</td></tr>');
        }
    }

    @IsTest
    static void testMissingSecOrderBy() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_MissingSecOrderBy(r.Id));
        System.assert(result.Generated_SOQL__c.containsIgnoreCase('WITH SECURITY_ENFORCED'));
    }

    // ── cleanSoql: missing SECURITY_ENFORCED append ───────────────────────────

    private class StubJob_MissingSecAppend extends StubJob {
        public StubJob_MissingSecAppend(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            callCount++;
            if (callCount == 1) return buildOkResponse('SELECT Name FROM Opportunity LIMIT 5');
            if (callCount == 2) return buildOkResponse(minHtml());
            return buildOkResponse('<tr><td>Row</td></tr>');
        }
    }

    @IsTest
    static void testMissingSecAppend() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_MissingSecAppend(r.Id));
        System.assert(result.Generated_SOQL__c.containsIgnoreCase('WITH SECURITY_ENFORCED'));
    }

    // ── cleanSoql: missing LIMIT ──────────────────────────────────────────────

    private class StubJob_MissingLimit extends StubJob {
        public StubJob_MissingLimit(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            callCount++;
            if (callCount == 1) return buildOkResponse('SELECT Name FROM Opportunity WITH SECURITY_ENFORCED');
            if (callCount == 2) return buildOkResponse(minHtml());
            return buildOkResponse('<tr><td>Row</td></tr>');
        }
    }

    @IsTest
    static void testMissingLimit() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_MissingLimit(r.Id));
        System.assert(result.Generated_SOQL__c.containsIgnoreCase('LIMIT'));
    }

    // ── cleanSoql: markdown fences ────────────────────────────────────────────

    private class StubJob_MarkdownFences extends StubJob {
        public StubJob_MarkdownFences(Id rid) { super(rid); }
        protected override String makeHttpCall(String b) {
            callCount++;
            if (callCount == 1) return buildOkResponse('```soql\nSELECT Name FROM Opportunity WITH SECURITY_ENFORCED LIMIT 5\n```');
            if (callCount == 2) return buildOkResponse(minHtml());
            return buildOkResponse('<tr><td>Row</td></tr>');
        }
    }

    @IsTest
    static void testMarkdownFences() {
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob_MarkdownFences(r.Id));
        System.assert(!result.Generated_SOQL__c.contains('```'));
    }

    // ── Knowledge base injection ──────────────────────────────────────────────

    @IsTest
    static void testKnowledgeBaseInjection() {
        insert new AI_Schema_Knowledge__c(
            Object_API_Name__c = 'Opportunity', Knowledge_Type__c = 'SuccessPattern',
            Lesson__c = 'Use StageName for pipeline filters.', Confidence_Score__c = 0.9,
            Use_Count__c = 1, Is_Active__c = true
        );
        AI_Report__c r = makeReport();
        AI_Report__c result = run(new StubJob(r.Id));
        System.assertEquals('Sent', result.Status__c);
    }

    // ── AiInsightController.submitRequest validation ──────────────────────────

    @IsTest
    static void testSubmitRequestBlankText() {
        Boolean threw = false;
        try { AiInsightController.submitRequest('', 'T', 'THIS_QUARTER', 'MINE'); } catch (AuraHandledException e) { threw = true; }
        System.assert(threw);
    }

    @IsTest
    static void testGetSubordinates() {
        List<User> subs = AiInsightController.getSubordinates();
        System.assertNotEquals(null, subs);
    }

    @IsTest
    static void testGetMyReports() {
        AI_Report__c r = makeReport();
        List<AI_Report__c> reports = AiInsightController.getMyReports();
        System.assert(reports.size() >= 1);
    }
}
