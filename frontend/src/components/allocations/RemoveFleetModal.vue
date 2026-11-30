<script setup>
import { computed, ref, watch } from 'vue'
import api, { errorMessage, unwrap } from '@/lib/api'
import BaseButton from '@/components/ui/BaseButton.vue'
import BaseInput from '@/components/ui/BaseInput.vue'
import BaseModal from '@/components/ui/BaseModal.vue'

// Removes several vehicles or drivers at once from the allocation page.
// Open when `kind` is 'driver' or 'vehicle'. The admin ticks the items, clicks Confirm,
// then answers "Are you sure?" before anything is removed. Sends `removed` when done.
// Items with a scheduled or ongoing trip (`remove_blocker`) cannot be ticked.
const props = defineProps({
  kind: { type: String, default: '' },
  items: { type: Array, default: () => [] },
})

const emit = defineEmits(['close', 'removed'])

const search = ref('')
const selected = ref(new Set())
const confirming = ref(false)
const removing = ref(false)
const formError = ref('')

const isDriver = computed(() => props.kind === 'driver')
const noun = computed(() => (isDriver.value ? 'driver' : 'vehicle'))

function labelOf(item) {
  return isDriver.value ? item.name : `${item.vehicle_model} · ${item.plate_number}`
}

function detailOf(item) {
  if (!isDriver.value) return `Capacity: ${item.capacity ?? '—'}`
  return [item.contact_number || 'No contact number', item.license_number && `Lic. no. ${item.license_number}`]
    .filter(Boolean)
    .join(' · ')
}

// Start fresh each time the window opens.
watch(
  () => props.kind,
  () => {
    search.value = ''
    selected.value = new Set()
    confirming.value = false
    formError.value = ''
  },
)

const visibleItems = computed(() => {
  const query = search.value.trim().toLowerCase()
  if (!query) return props.items
  return props.items.filter((item) =>
    [labelOf(item), detailOf(item)].join(' ').toLowerCase().includes(query),
  )
})

const selectableVisible = computed(() => visibleItems.value.filter((item) => !item.remove_blocker))

const allVisibleSelected = computed(
  () =>
    selectableVisible.value.length > 0 &&
    selectableVisible.value.every((item) => selected.value.has(item.id)),
)

const selectedItems = computed(() => props.items.filter((item) => selected.value.has(item.id)))

function toggle(item) {
  if (item.remove_blocker) return
  const next = new Set(selected.value)
  next.has(item.id) ? next.delete(item.id) : next.add(item.id)
  selected.value = next
}

function toggleAll() {
  const next = new Set(selected.value)
  const select = !allVisibleSelected.value
  selectableVisible.value.forEach((item) => (select ? next.add(item.id) : next.delete(item.id)))
  selected.value = next
}

function askConfirm() {
  formError.value = ''
  if (selectedItems.value.length) confirming.value = true
}

async function remove() {
  removing.value = true
  formError.value = ''
  try {
    const path = isDriver.value ? '/allocation-drivers/remove' : '/allocation-vehicles/remove'
    const result = unwrap(await api.post(path, { ids: selectedItems.value.map((item) => item.id) }))
    confirming.value = false
    emit('removed', { kind: props.kind, ids: selectedItems.value.map((item) => item.id), result })
  } catch (error) {
    confirming.value = false
    formError.value = errorMessage(error, `Unable to remove the selected ${noun.value}s.`)
  } finally {
    removing.value = false
  }
}
</script>

<template>
  <BaseModal
    :open="Boolean(kind)"
    :title="`Remove ${noun}s`"
    :subtitle="`Select the ${noun}s to remove, then click Confirm.`"
    @close="emit('close')"
  >
    <div class="flex flex-col gap-3">
      <BaseInput v-model="search" type="search" :placeholder="`Search ${noun}s...`" />

      <div class="flex items-center justify-between text-small text-ink-muted">
        <label class="inline-flex cursor-pointer items-center gap-2">
          <input
            type="checkbox"
            class="h-4 w-4 accent-red-600"
            :checked="allVisibleSelected"
            :disabled="!selectableVisible.length"
            @change="toggleAll"
          />
          Select all
        </label>
        <span>{{ selected.size }} selected</span>
      </div>

      <p v-if="!visibleItems.length" class="py-6 text-center text-small text-ink-muted">
        No {{ noun }}s found.
      </p>
      <ul v-else class="max-h-80 divide-y divide-line overflow-y-auto rounded-card border border-line">
        <li v-for="item in visibleItems" :key="item.id">
          <label
            class="flex items-center gap-3 px-3 py-3"
            :class="item.remove_blocker ? 'cursor-not-allowed opacity-60' : 'cursor-pointer hover:bg-neutral-50'"
          >
            <input
              type="checkbox"
              class="h-4 w-4 shrink-0 accent-red-600"
              :checked="selected.has(item.id)"
              :disabled="Boolean(item.remove_blocker)"
              @change="toggle(item)"
            />
            <span class="min-w-0 flex-1">
              <span class="block truncate text-small font-medium text-ink">{{ labelOf(item) }}</span>
              <span class="block truncate text-small text-ink-muted">{{ detailOf(item) }}</span>
            </span>
            <span v-if="item.remove_blocker" class="shrink-0 text-small text-secondary-700">
              {{ item.remove_blocker }}
            </span>
          </label>
        </li>
      </ul>

      <p class="text-small text-ink-muted">
        {{ isDriver ? 'Drivers' : 'Vehicles' }} with a scheduled or ongoing trip cannot be removed.
        {{ isDriver ? 'Drivers' : 'Vehicles' }} with past trips or records are archived instead of deleted,
        so trip history stays intact.
      </p>

      <p v-if="formError" class="rounded-card bg-red-50 p-3 text-small font-medium text-red-700">
        {{ formError }}
      </p>
    </div>

    <template #footer>
      <BaseButton variant="outline" @click="emit('close')">Cancel</BaseButton>
      <BaseButton variant="danger" :disabled="!selected.size" @click="askConfirm">Confirm</BaseButton>
    </template>
  </BaseModal>

  <!-- "Are you sure?" -->
  <BaseModal
    :open="confirming"
    :title="`Remove ${selectedItems.length} ${noun}${selectedItems.length === 1 ? '' : 's'}?`"
    @close="confirming = false"
  >
    <p class="text-small text-ink">
      Are you sure you want to remove the following {{ noun }}{{ selectedItems.length === 1 ? '' : 's' }}?
      {{ selectedItems.length === 1 ? 'It' : 'They' }} will no longer appear on the allocation page or in
      the {{ noun }} dropdowns.
    </p>
    <ul class="mt-3 max-h-60 list-disc overflow-y-auto pl-5 text-small font-medium text-ink">
      <li v-for="item in selectedItems" :key="item.id">{{ labelOf(item) }}</li>
    </ul>

    <template #footer>
      <BaseButton variant="outline" :disabled="removing" @click="confirming = false">No, go back</BaseButton>
      <BaseButton variant="danger" :loading="removing" @click="remove">Yes, remove</BaseButton>
    </template>
  </BaseModal>
</template>
