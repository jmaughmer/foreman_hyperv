// Foreman's activate_select2 anchors a modal select's Select2 dropdown to the
// .modal element itself. The modal body scrolls independently, so Select2's
// document-offset math lands the list above the field by the scroll amount.
// Re-anchor the Hyper-V selects to the body once the modal is shown, keeping
// the rest of Foreman's option shape (language, width, clear/placeholder).
// ES5, because eslint runs with ecmaVersion 5.
// The partial renders once per NIC row, so bind the handler only once.
if (!window.hypervInterfaceModalSelect2Bound) {
  window.hypervInterfaceModalSelect2Bound = true;
  $(document).on('shown.bs.modal', '#interfaceModal', function () {
    var lang = document.documentElement.getAttribute('lang') || 'en';
    $(this).find('select[name*="[compute_attributes]"]').each(function () {
      var allowClear = $(this).hasClass('include_blank');
      $(this).select2('destroy').select2({
        dropdownParent: $(document.body),
        language: lang,
        width: '100%',
        allowClear: allowClear,
        formatNoMatches: __('No matches found'),
        placeholder: allowClear ? $(this).data('placeholder') || '' : { id: '-1', text: '' }
      });
    });
  });
}
