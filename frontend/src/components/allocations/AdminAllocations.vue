<script setup>
import { computed, ref, watch } from 'vue'
import { useAllocations } from '@/composables/useAllocations'
import { useToast } from '@/composables/useToast'
import { useNotificationStore } from '@/stores/notifications'
import { useAuthStore } from '@/stores/auth'
import { formatDate, TRIP_TYPE_DESCRIPTIONS } from '@/lib/format'
import {
  allocationStatusLabel,
  canPrint,
  canReassign,
  passengerText,
  requestNumber,
  whenText,
} from '@/lib/allocations'
import BaseButton from '@/components/ui/BaseButton.vue'
import RefreshButton from '@/components/ui/RefreshButton.vue'
import BaseCard from '@/components/ui/BaseCard.vue'
import BaseInput from '@/components/ui/BaseInput.vue'
import BaseModal from '@/components/ui/BaseModal.vue'
import BaseSelect from '@/components/ui/BaseSelect.vue'
import EmptyState from '@/components/ui/EmptyState.vue'
import LoadError from '@/components/ui/LoadError.vue'
import PaginationBar from '@/components/ui/PaginationBar.vue'
import SegmentedControl from '@/components/ui/SegmentedControl.vue'
import StatusBadge from '@/components/ui/StatusBadge.vue'
import TripTypeBadge from '@/components/ui/TripTypeBadge.vue'
import AllocationModal from '@/components/allocations/AllocationModal.vue'
import PrintableTripRequest from '@/components/allocations/PrintableTripRequest.vue'
import QuickAddModal from '@/components/allocations/QuickAddModal.vue'
import RemoveFleetModal from '@/components/allocations/RemoveFleetModal.vue'

// The allocation page for administrators.
// New allocations are made when a vehicle request is approved (Vehicle Requests page).
const toast = useToast()
const notifications = useNotificationStore()
const auth = useAuthStore()

const {
  admins,
  loading,
  loadError,
  counts,
  pendingByAllocation,
  conflicts,
  conflictedAllocations,
  conflictTexts,
  vehicleList,
  driverList,
  summaryRows,
  load,
  addVehicle,
  addDriver,
  updateVehicle,
  updateDriver,
  removeVehicles,
  removeDrivers,
} = useAllocations()

const PAGE_SIZE = 10

const search = ref('')
const typeFilter = ref('')
const statusFilter = ref('')
const monthFilter = ref('') // '' = all months, '01' to '12'
const yearFilter = ref('') // '' = all years, for example '2026'
const page = ref(1)

const modalOpen = ref(false)
const editing = ref(null)
const viewTarget = ref(null)
const printTarget = ref(null)
const printNotice = ref('')

// 'vehicle' or 'driver' while the "Add" (or "Edit") window is open.
const quickAdd = ref('')
// The vehicle or driver being edited (null when adding).
const quickEditItem = ref(null)
// 'vehicle' or 'driver' while the "Remove" window is open.
const removeKind = ref('')

const removeItems = computed(() =>
  removeKind.value === 'driver' ? driverList.value : removeKind.value === 'vehicle' ? vehicleList.value : [],
)

const tones = {
  primary: 'bg-primary-50 text-primary-700',
  secondary: 'bg-secondary-50 text-secondary-700',
  danger: 'bg-red-50 text-red-700',
}

const stats = computed(() => [
  { label: 'Scheduled trips', value: counts.value.scheduled, tone: 'primary' },
  { label: 'Ongoing trips', value: counts.value.in_progress, tone: 'secondary' },
  { label: 'Completed trips', value: counts.value.completed, tone: 'primary' },
])

// Availability is for today.
const dotClass = { green: 'bg-primary', orange: 'bg-secondary', red: 'bg-red-500' }
const dotLabel = { green: 'Available', orange: 'Scheduled today', red: 'On a trip now' }

const kindLabel = {
  allocation: 'Trip',
}

// The first conflicted trip that can still be reassigned (scheduled trips only).
const resolvableConflict = computed(() =>
  conflictedAllocations.value.find((allocation) => canReassign(allocation)),
)

/* ================= SUMMARY ================= */

const MONTHS = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
]

const monthOptions = MONTHS.map((name, index) => ({
  value: String(index + 1).padStart(2, '0'),
  label: name,
}))

// Years that have a trip. The current year is always there.
const yearOptions = computed(() => {
  const years = new Set([String(new Date().getFullYear())])

  summaryRows.value.forEach((row) => {
    const year = String(row.date ?? '').slice(0, 4)
    if (/^\d{4}$/.test(year)) years.add(year)
  })

  return [...years].sort((a, b) => b.localeCompare(a)).map((year) => ({ value: year, label: year }))
})

// Rows that match the Month and Year filters (the trip date is YYYY-MM-DD).
const dateRows = computed(() =>
  summaryRows.value.filter((row) => {
    const date = String(row.date ?? '')
    if (yearFilter.value && date.slice(0, 4) !== yearFilter.value) return false
    if (monthFilter.value && date.slice(5, 7) !== monthFilter.value) return false
    return true
  }),
)

function countOf(type) {
  return dateRows.value.filter((row) => row.tripType === type).length
}

const typeOptions = computed(() => [
  { value: '', label: `All (${dateRows.value.length})` },
  {
    value: 'inclusive',
    label: `${TRIP_TYPE_DESCRIPTIONS.inclusive} (${countOf('inclusive')})`,
    dot: 'bg-primary',
  },
  {
    value: 'exclusive',
    label: `${TRIP_TYPE_DESCRIPTIONS.exclusive} (${countOf('exclusive')})`,
    dot: 'bg-secondary',
  },
])

const statusOptions = computed(() => {
  const countOfStatus = (status) =>
    dateRows.value.filter((row) => row.allocation.status === status).length

  return [
    { value: 'scheduled', label: `Scheduled (${countOfStatus('scheduled')})` },
    { value: 'in_progress', label: `Ongoing (${countOfStatus('in_progress')})` },
    { value: 'completed', label: `Completed (${countOfStatus('completed')})` },
  ]
})

// The trip type is the one the faculty member chose on the request form.
// The order of the rows is set in useAllocations.
const visibleRows = computed(() => {
  const query = search.value.trim().toLowerCase()

  return dateRows.value.filter((row) => {
    if (typeFilter.value && row.tripType !== typeFilter.value) return false
    if (statusFilter.value && row.allocation.status !== statusFilter.value) return false
    if (!query) return true

    const item = row.allocation
    return [
      row.destination,
      row.requester,
      row.requesterDepartment,
      row.requesterContact,
      row.bookingSource === 'on_site' ? 'on-site' : 'online',
      item?.driver?.name,
      item?.vehicle?.plate_number,
      item?.vehicle?.vehicle_model,
    ]
      .join(' ')
      .toLowerCase()
      .includes(query)
  })
})

/* ================= PAGINATION ================= */

const pageCount = computed(() => Math.max(1, Math.ceil(visibleRows.value.length / PAGE_SIZE)))

const pageRows = computed(() =>
  visibleRows.value.slice((page.value - 1) * PAGE_SIZE, page.value * PAGE_SIZE),
)

const paginationMeta = computed(() => ({
  current_page: page.value,
  last_page: pageCount.value,
  total: visibleRows.value.length,
}))

// Go back to the first page when the search or filter changes.
watch([search, typeFilter, statusFilter, monthFilter, yearFilter], () => {
  page.value = 1
})

// If the list gets shorter (for example after a reload), stay on a page that exists.
watch(pageCount, (count) => {
  if (page.value > count) page.value = count
})

/* ================= ACTIONS ================= */

// Reload the page data and the menu badges.
async function reload() {
  await load()
  notifications.refresh()
}

function openEdit(allocation) {
  editing.value = allocation
  modalOpen.value = true
}

async function onSaved() {
  modalOpen.value = false
  await reload()
  toast.success('Allocation updated.')
}

function openPrint(allocation, notice = '') {
  printNotice.value = notice
  printTarget.value = allocation
}

function openView(row) {
  viewTarget.value = row
}

function openRequestForm(row) {
  viewTarget.value = null
  openPrint(row.allocation)
}

// Clicking a trip row opens its details; buttons keep doing their own job.
function onRowClick(event, row) {
  if (event.target.closest('a, button')) return

  if (row.allocation) openView(row)
}

function onQuickAdded({ kind, item }) {
  if (kind === 'driver') {
    addDriver(item)
    toast.success('Driver added.')
  } else {
    addVehicle(item)
    toast.success('Vehicle added.')
  }
  closeQuickAdd()
}

function openQuickEdit(kind, item) {
  quickEditItem.value = item
  quickAdd.value = kind
}

function closeQuickAdd() {
  quickAdd.value = ''
  quickEditItem.value = null
}

function onQuickUpdated({ kind, item }) {
  if (kind === 'driver') {
    updateDriver(item)
    toast.success('Driver updated.')
  } else {
    updateVehicle(item)
    toast.success('Vehicle updated.')
  }
  closeQuickAdd()
}

function onRemoved({ kind, ids }) {
  const noun = kind === 'driver' ? 'driver' : 'vehicle'
  if (kind === 'driver') removeDrivers(ids)
  else removeVehicles(ids)
  removeKind.value = ''
  toast.success(`${ids.length} ${noun}${ids.length === 1 ? '' : 's'} removed.`)
}

</script>

<template>
  <div class="flex flex-col gap-page">
    <!-- Header -->
    <div class="page-header">
      <div class="page-header-copy">
        <h1 class="text-page-title">Vehicle-Driver Allocation</h1>
        <p class="mt-1 text-small text-ink-muted">
          {{
            auth.isAdministratorOrStaff
              ? 'Manage scheduled, ongoing, and completed trips.'
              : 'View scheduled, ongoing, and completed trips.'
          }}
        </p>
      </div>
      <div class="page-actions">
        <RefreshButton :loading="loading" label="Refresh allocations" @click="reload" />
      </div>
    </div>

    <LoadError :message="loadError" @retry="reload" />

    <!-- Conflict banner -->
    <div
      v-if="conflictedAllocations.length"
      role="alert"
      class="flex flex-wrap items-center justify-between gap-3 rounded-card border border-red-200 bg-red-50 p-card text-small text-red-800"
    >
      <p class="min-w-0 flex-1 font-medium">
        {{ conflictTexts.length }} conflict{{ conflictTexts.length > 1 ? 's' : '' }} detected:
        {{ conflictTexts.join(' · ') }}.
        {{
          auth.isAdministratorOrStaff
            ? 'Please resolve before confirming the schedule.'
            : 'Please contact an administrator to resolve this conflict.'
        }}
      </p>
      <BaseButton
        v-if="auth.isAdministratorOrStaff && resolvableConflict"
        size="sm"
        variant="outline"
        @click="openEdit(resolvableConflict)"
      >
        Resolve
      </BaseButton>
    </div>

    <!-- Vehicles and drivers -->
    <div class="grid grid-cols-1 gap-page lg:grid-cols-2">
      <BaseCard title="Vehicles" subtitle="Availability today" :padded="false">
        <template #actions>
          <div v-if="auth.isAdministratorOrStaff" class="flex shrink-0 gap-2">
            <BaseButton
              size="sm"
              variant="outline"
              :disabled="!vehicleList.length"
              @click="removeKind = 'vehicle'"
            >
              Remove
            </BaseButton>
            <BaseButton size="sm" @click="quickAdd = 'vehicle'">+ Add vehicle</BaseButton>
          </div>
        </template>

        <EmptyState v-if="!loading && !vehicleList.length" title="No vehicles found" />
        <ul v-else class="max-h-80 divide-y divide-line overflow-y-auto">
          <li v-for="item in vehicleList" :key="item.id" class="flex items-center gap-3 px-card py-3">
            <div class="min-w-0 flex-1">
              <p class="truncate text-small font-medium text-ink">
                {{ item.vehicle_model }} · {{ item.plate_number }}
              </p>
              <p class="text-small text-ink-muted">Capacity: {{ item.capacity ?? '—' }}</p>
            </div>
            <button
              v-if="auth.isAdministratorOrStaff"
              type="button"
              class="shrink-0 rounded-card p-1.5 text-ink-muted hover:bg-neutral-100 hover:text-ink"
              :title="`Edit ${item.plate_number}`"
              @click="openQuickEdit('vehicle', item)"
            >
              <span class="sr-only">Edit {{ item.vehicle_model }} · {{ item.plate_number }}</span>
              <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="M12 20h9" /><path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z" />
              </svg>
            </button>
            <span
              class="h-2.5 w-2.5 shrink-0 rounded-full"
              :class="dotClass[item.state]"
              :title="dotLabel[item.state]"
              :aria-label="dotLabel[item.state]"
            />
          </li>
        </ul>
      </BaseCard>

      <BaseCard title="Drivers" subtitle="Availability today" :padded="false">
        <template #actions>
          <div v-if="auth.isAdministratorOrStaff" class="flex shrink-0 gap-2">
            <BaseButton
              size="sm"
              variant="outline"
              :disabled="!driverList.length"
              @click="removeKind = 'driver'"
            >
              Remove
            </BaseButton>
            <BaseButton size="sm" @click="quickAdd = 'driver'">+ Add driver</BaseButton>
          </div>
        </template>

        <EmptyState v-if="!loading && !driverList.length" title="No drivers found" />
        <ul v-else class="max-h-80 divide-y divide-line overflow-y-auto">
          <li v-for="item in driverList" :key="item.id" class="flex items-center gap-3 px-card py-3">
            <div class="min-w-0 flex-1">
              <p class="truncate text-small font-medium text-ink">{{ item.name }}</p>
              <p class="truncate text-small text-ink-muted">
                {{ item.contact_number || 'No contact number'
                }}{{ item.license_expiry_date ? ` · Lic. exp. ${formatDate(item.license_expiry_date)}` : '' }}
              </p>
            </div>
            <button
              v-if="auth.isAdministratorOrStaff"
              type="button"
              class="shrink-0 rounded-card p-1.5 text-ink-muted hover:bg-neutral-100 hover:text-ink"
              :title="`Edit ${item.name}`"
              @click="openQuickEdit('driver', item)"
            >
              <span class="sr-only">Edit {{ item.name }}</span>
              <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="M12 20h9" /><path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z" />
              </svg>
            </button>
            <span
              class="h-2.5 w-2.5 shrink-0 rounded-full"
              :class="dotClass[item.state]"
              :title="dotLabel[item.state]"
              :aria-label="dotLabel[item.state]"
            />
          </li>
        </ul>
      </BaseCard>
    </div>

    <p class="flex flex-wrap gap-4 text-small text-ink-muted">
      <span v-for="(label, key) in dotLabel" :key="key" class="inline-flex items-center gap-1.5">
        <i class="h-2.5 w-2.5 rounded-full" :class="dotClass[key]" /> {{ label }}
      </span>
    </p>

    <!-- Trip status summary -->
    <div class="grid grid-cols-2 gap-3 lg:grid-cols-4">
      <div v-for="stat in stats" :key="stat.label" class="stat-card">
        <span
          class="inline-flex rounded-full px-2 py-0.5 text-small font-medium"
          :class="tones[stat.tone]"
        >
          {{ stat.label }}
        </span>
        <p class="mt-2 text-2xl font-bold">{{ stat.value }}</p>
      </div>
    </div>

    <!-- Allocated trip details -->
    <BaseCard title="Allocated Trip Details" :padded="false">
      <div class="flex flex-col gap-3 border-b border-line p-card">
        <BaseInput
          v-model="search"
          type="search"
          placeholder="Search allocations..."
        />
        <SegmentedControl v-model="typeFilter" :options="typeOptions" label="Trip type" />
        <div class="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <BaseSelect
            v-model="monthFilter"
            label="Month"
            placeholder="All months"
            allow-empty
            :options="monthOptions"
          />
          <BaseSelect
            v-model="yearFilter"
            label="Year"
            placeholder="All years"
            allow-empty
            :options="yearOptions"
          />
          <BaseSelect
            v-model="statusFilter"
            label="Status"
            placeholder="All statuses"
            allow-empty
            :options="statusOptions"
          />
        </div>
      </div>

      <div v-if="loading" class="flex justify-center p-12">
        <div class="h-8 w-8 animate-spin rounded-full border-2 border-line border-t-primary" />
      </div>

      <EmptyState
        v-else-if="!visibleRows.length"
        title="Nothing found"
        :message="
          typeFilter || statusFilter || search || monthFilter || yearFilter
            ? 'No trips match your filters.'
            : 'Scheduled, ongoing, and completed trips will appear here.'
        "
      />

      <div
        v-if="!loading && visibleRows.length"
        class="hidden grid-cols-[minmax(0,1fr)_minmax(0,1fr)_minmax(0,1fr)_7rem_12rem] items-center gap-3 border-b border-line bg-neutral-50 px-card py-3 text-small font-semibold uppercase tracking-wide text-ink-muted lg:grid"
      >
        <div class="min-w-0">Trip / Status</div>
        <div class="min-w-0">Vehicle / Driver</div>
        <div class="min-w-0">Date / Conflict</div>
        <div class="min-w-0">Passengers</div>
        <div class="min-w-0 text-right">Action</div>
      </div>

      <ul v-if="!loading && visibleRows.length" class="divide-y divide-line">
        <li
          v-for="row in pageRows"
          :key="row.key"
          class="flex cursor-pointer flex-col gap-3 p-card transition-colors hover:bg-neutral-50 lg:grid lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)_minmax(0,1fr)_7rem_12rem] lg:items-center"
          tabindex="0"
          @click="onRowClick($event, row)"
          @keydown.enter="onRowClick($event, row)"
        >
          <!-- Trip -->
          <div class="min-w-0">
            <p class="truncate font-medium text-ink">
              {{ requestNumber(row.requestId ?? row.allocation?.id) }} · {{ row.destination ?? '—' }}
            </p>
            <p class="truncate text-small text-ink-muted">
              {{ row.requester ?? '—' }}
            </p>
            <div class="mt-1.5 flex flex-wrap items-center gap-2">
              <span class="text-small text-ink-muted">{{ kindLabel[row.kind] }}</span>
              <span
                class="rounded-full px-2 py-1 text-xs font-medium"
                :class="row.bookingSource === 'on_site' ? 'bg-secondary-50 text-secondary-700' : 'bg-neutral-100 text-ink-muted'"
              >
                {{ row.bookingSource === 'on_site' ? 'On-Site' : 'Online' }}
              </span>
              <TripTypeBadge :type="row.tripType" />
              <StatusBadge
                v-if="row.allocation"
                :status="row.allocation.status ?? 'scheduled'"
                :label="allocationStatusLabel(row.allocation.status ?? 'scheduled')"
              />
              <StatusBadge v-else-if="row.request" :status="row.request.status" />
            </div>
          </div>

          <!-- Vehicle and driver -->
          <div class="min-w-0 text-small">
            <template v-if="row.allocation">
              <p class="truncate text-ink">
                {{ row.allocation.vehicle?.vehicle_model ?? '—' }} ·
                {{ row.allocation.vehicle?.plate_number ?? '—' }}
              </p>
              <p class="truncate text-ink-muted">{{ row.allocation.driver?.name ?? '—' }}</p>
            </template>
            <p v-else class="italic text-ink-muted">Not yet assigned</p>
          </div>

          <!-- Date and conflict -->
          <div class="min-w-0 text-small">
            <p class="text-ink">{{ whenText(row.date, row.time) }}</p>
            <p v-if="row.allocation && pendingByAllocation[row.allocation.id]" class="text-secondary-700">
              Date change requested
            </p>
            <p
              v-if="row.allocation"
              class="font-medium"
              :class="conflicts[row.allocation.id] ? 'text-red-600' : 'text-primary-700'"
            >
              {{ conflicts[row.allocation.id] ? '⚠ Conflict' : '✓ No conflict' }}
            </p>
          </div>

          <!-- Number of passengers -->
          <div class="min-w-0 text-small">
            <p class="text-ink">{{ passengerText(row.passengers) }}</p>
          </div>

          <!-- Actions -->
          <div class="flex min-w-0 flex-wrap items-center gap-2 lg:justify-end">
            <template v-if="row.kind === 'allocation'">
              <!-- Reassign is for scheduled trips only. It turns red when there is a conflict. -->
              <BaseButton
                v-if="auth.isAdministratorOrStaff && canReassign(row.allocation)"
                size="sm"
                :variant="conflicts[row.allocation.id] ? 'danger' : 'outline'"
                @click="openEdit(row.allocation)"
              >
                Reassign
              </BaseButton>
              <BaseButton size="sm" variant="ghost" @click="openView(row)">
                View
              </BaseButton>
              <BaseButton
                v-if="canPrint(row.allocation)"
                size="sm"
                variant="ghost"
                @click="openPrint(row.allocation)"
              >
                Print / Send
              </BaseButton>
            </template>

          </div>
        </li>
      </ul>

      <PaginationBar v-if="!loading" :meta="paginationMeta" @change="(value) => (page = value)" />
    </BaseCard>

    <BaseModal
      :open="Boolean(viewTarget)"
      title="Trip details"
      subtitle="Allocated trip information"
      @close="viewTarget = null"
    >
      <div v-if="viewTarget" class="grid grid-cols-1 gap-4 text-small sm:grid-cols-2">
        <div>
          <p class="text-ink-muted">Request</p>
          <p class="font-medium">{{ requestNumber(viewTarget.requestId) }}</p>
        </div>
        <div>
          <p class="text-ink-muted">Status</p>
          <StatusBadge
            :status="viewTarget.allocation.status ?? 'scheduled'"
            :label="allocationStatusLabel(viewTarget.allocation.status ?? 'scheduled')"
          />
        </div>
        <div>
          <p class="text-ink-muted">Destination</p>
          <p class="font-medium">{{ viewTarget.destination ?? '—' }}</p>
        </div>
        <div>
          <p class="text-ink-muted">Requester</p>
          <p class="font-medium">{{ viewTarget.requester ?? '—' }}</p>
        </div>
        <div>
          <p class="text-ink-muted">Booking source</p>
          <p class="font-medium">{{ viewTarget.bookingSource === 'on_site' ? 'On-Site' : 'Online' }}</p>
        </div>
        <template v-if="viewTarget.bookingSource === 'on_site'">
          <div>
            <p class="text-ink-muted">Office/Department</p>
            <p class="font-medium">{{ viewTarget.requesterDepartment ?? '—' }}</p>
          </div>
          <div>
            <p class="text-ink-muted">Contact Number</p>
            <p class="font-medium">{{ viewTarget.requesterContact ?? '—' }}</p>
          </div>
        </template>
        <div>
          <p class="text-ink-muted">Date and time</p>
          <p class="font-medium">{{ whenText(viewTarget.date, viewTarget.time) }}</p>
        </div>
        <div>
          <p class="text-ink-muted">Passengers</p>
          <p class="font-medium">{{ passengerText(viewTarget.passengers) }}</p>
        </div>
        <div>
          <p class="text-ink-muted">Vehicle</p>
          <p class="font-medium">
            {{ viewTarget.allocation.vehicle?.vehicle_model ?? '—' }} ·
            {{ viewTarget.allocation.vehicle?.plate_number ?? '—' }}
          </p>
        </div>
        <div>
          <p class="text-ink-muted">Driver</p>
          <p class="font-medium">{{ viewTarget.allocation.driver?.name ?? '—' }}</p>
        </div>
        <div class="sm:col-span-2">
          <p class="text-ink-muted">Purpose</p>
          <p class="font-medium">{{ viewTarget.allocation.trip?.purpose ?? '—' }}</p>
        </div>
      </div>
      <template #footer>
        <BaseButton
          v-if="viewTarget && canPrint(viewTarget.allocation)"
          size="sm"
          variant="outline"
          @click="openRequestForm(viewTarget)"
        >
          View / Print request
        </BaseButton>
        <BaseButton size="sm" @click="viewTarget = null">Close</BaseButton>
      </template>
    </BaseModal>

    <AllocationModal
      v-if="auth.isAdministratorOrStaff"
      :open="modalOpen"
      :allocation="editing"
      @close="modalOpen = false"
      @saved="onSaved"
    />

    <QuickAddModal
      v-if="auth.isAdministratorOrStaff"
      :kind="quickAdd"
      :item="quickEditItem"
      @close="closeQuickAdd"
      @created="onQuickAdded"
      @updated="onQuickUpdated"
    />

    <RemoveFleetModal
      v-if="auth.isAdministratorOrStaff"
      :kind="removeKind"
      :items="removeItems"
      @close="removeKind = ''"
      @removed="onRemoved"
    />

    <PrintableTripRequest
      :allocation="printTarget"
      :notice="printNotice"
      :admins="admins"
      @close="printTarget = null"
      @sent="reload"
    />


  </div>
</template>
