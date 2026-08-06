$(document).ready(function() {

    $('#listing_tabs a:first').tab('show');

    $("#new_lowest_link").click(function () {
      $('#listing_tabs a[href="#tabs-new"]').tab('show');
    });

    $("#used_lowest_link").click(function () {
      $('#listing_tabs a[href="#tabs-used"]').tab('show');
    });

    $(".fancybox-button").fancybox({
      prevEffect		: 'none',
      nextEffect		: 'none',
      closeBtn		: false,
      helpers		: {
        title	: { type : 'inside' },
        buttons	: {}
      }
    });
});
