import { LightningElement, api, track, wire } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import submitRequest    from '@salesforce/apex/AiInsightController.submitRequest';
import getSubordinates  from '@salesforce/apex/AiInsightController.getSubordinates';
import getMyReports     from '@salesforce/apex/AiInsightController.getMyReports';
import getReportSOQL    from '@salesforce/apex/AiInsightController.getReportSOQL';

const DATE_RANGE_OPTIONS = [
    { label: 'Current week',            value: 'THIS_WEEK' },
    { label: 'Last 2 weeks',            value: 'LAST_N_DAYS:14' },
    { label: 'Upcoming 2 weeks',        value: 'NEXT_N_DAYS:14' },
    { label: 'Current month',           value: 'THIS_MONTH' },
    { label: 'Next month',              value: 'NEXT_MONTH' },
    { label: 'Last quarter',            value: 'LAST_QUARTER' },
    { label: 'Current quarter',         value: 'THIS_QUARTER' },
    { label: 'Upcoming quarter',        value: 'NEXT_QUARTER' },
    { label: 'Current financial year',  value: 'THIS_FISCAL_YEAR' },
    { label: 'Last financial year',     value: 'LAST_FISCAL_YEAR' },
];

export default class AiInsightRequestForm extends LightningElement {
    @api componentTitle = 'AI Insights';

    @track requestText    = '';
    @track reportTitle    = '';
    @track submitted      = false;
    @track submitError    = '';
    @track isSubmitting   = false;
    @track reports        = [];
    @track isLoading      = true;
    @track isLoadingOwners = true;
    @track dateRange      = 'THIS_FISCAL_YEAR';
    @track ownerFilter    = 'MINE';
    @track ownerOptions   = [];

    dateRangeOptions = DATE_RANGE_OPTIONS;

    // Private state
    _soqlCache   = {};
    _soqlVisible = {};
    _refreshTimer;

    connectedCallback() {
        this.loadOwnerOptions();
        this.loadReports();
    }

    disconnectedCallback() {
        if (this._refreshTimer) clearInterval(this._refreshTimer);
    }

    async loadOwnerOptions() {
        this.isLoadingOwners = true;
        try {
            const subs = await getSubordinates();
            const opts = [{ label: 'My records', value: 'MINE' }];
            if (subs && subs.length > 0) {
                opts.push({ label: 'My team (me + direct reports)', value: 'MY_TEAM' });
                subs.forEach(u => opts.push({ label: u.Name, value: u.Id }));
            }
            opts.push({ label: 'All records (entire org)', value: 'ALL' });
            this.ownerOptions = opts;
        } catch (err) {
            this.ownerOptions = [
                { label: 'My records', value: 'MINE' },
                { label: 'All records (entire org)', value: 'ALL' },
            ];
        } finally {
            this.isLoadingOwners = false;
        }
    }

    async loadReports() {
        this.isLoading = true;
        try {
            const raw = await getMyReports();
            this.reports = (raw || []).map(r => ({
                ...r,
                statusClass: this.getStatusClass(r.Status__c),
                soqlVisible: this._soqlVisible[r.Id] || false,
                soqlText:    this._soqlCache[r.Id]    || null,
            }));

            // Auto-refresh if any report is in progress
            const inProgress = this.reports.some(r => r.Status__c === 'Queued' || r.Status__c === 'Processing');
            if (inProgress && !this._refreshTimer) {
                this._refreshTimer = setInterval(() => {
                    this.loadReports();
                }, 30000);
            } else if (!inProgress && this._refreshTimer) {
                clearInterval(this._refreshTimer);
                this._refreshTimer = null;
            }
        } catch (err) {
            console.error('loadReports error', err);
        } finally {
            this.isLoading = false;
        }
    }

    getStatusClass(status) {
        if (status === 'Sent')       return 'slds-theme_success';
        if (status === 'Failed')     return 'slds-theme_error';
        if (status === 'Processing') return 'slds-theme_warning';
        return '';
    }

    handleTitleChange(e)      { this.reportTitle = e.detail.value; }
    handleRequestChange(e)    { this.requestText = e.detail.value; }
    handleDateRangeChange(e)  { this.dateRange   = e.detail.value; }
    handleOwnerChange(e)      { this.ownerFilter  = e.detail.value; }

    get submitDisabled() {
        return this.isSubmitting || !(this.requestText || '').trim() || this.isLoadingOwners;
    }

    get hasReports() { return this.reports && this.reports.length > 0; }

    async handleSubmit() {
        this.isSubmitting = true;
        this.submitError  = '';
        try {
            await submitRequest({
                requestText:  this.requestText,
                reportTitle:  this.reportTitle,
                dateRange:    this.dateRange,
                ownerFilter:  this.ownerFilter,
            });
            this.submitted = true;
            this.loadReports();
        } catch (err) {
            this.submitError = err.body ? err.body.message : err.message;
        } finally {
            this.isSubmitting = false;
        }
    }

    handleReset() {
        this.submitted    = false;
        this.requestText  = '';
        this.reportTitle  = '';
        this.submitError  = '';
    }

    async handleViewSOQL(e) {
        const reportId = e.currentTarget.dataset.reportId;
        if (this._soqlVisible[reportId]) {
            this._soqlVisible[reportId] = false;
            this.refreshReportList();
            return;
        }
        if (!this._soqlCache[reportId]) {
            try {
                const soql = await getReportSOQL({ reportId });
                this._soqlCache[reportId] = soql || 'SOQL not available.';
            } catch (err) {
                this._soqlCache[reportId] = 'Could not load SOQL.';
            }
        }
        this._soqlVisible[reportId] = true;
        this.refreshReportList();
    }

    refreshReportList() {
        this.reports = this.reports.map(r => ({
            ...r,
            soqlVisible: this._soqlVisible[r.Id] || false,
            soqlText:    this._soqlCache[r.Id]    || null,
        }));
    }
}
